// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {PredictedHookSidecars, predictHookSidecars} from "script/PredictedHookSidecars.sol";
import {Script, console} from "forge-std/Script.sol";

import {V4Oracle, AggregatorV3Interface, IUniswapV3Pool} from "src/oracle/V4Oracle.sol";
import {LiquidationEscrow} from "src/vault/LiquidationEscrow.sol";
import {V4Vault} from "src/vault/V4Vault.sol";
import {V4Utils} from "src/vault/transformers/V4Utils.sol";
import {LiquidityCalculator, ILiquidityCalculator} from "src/shared/math/LiquidityCalculator.sol";
import {RevertHook} from "src/RevertHook.sol";
import {HookFeeController} from "src/hook/HookFeeController.sol";
import {HookAuctionController} from "src/hook/HookAuctionController.sol";
import {HookRouteController} from "src/hook/HookRouteController.sol";
import {RevertHookSwapActions} from "src/hook/RevertHookSwapActions.sol";
import {RevertHookPositionActions} from "src/hook/RevertHookPositionActions.sol";
import {RevertHookAutoLeverageActions} from "src/hook/RevertHookAutoLeverageActions.sol";
import {RevertHookAutoLendActions} from "src/hook/RevertHookAutoLendActions.sol";
import {RevertHookMigrationActions} from "src/hook/RevertHookMigrationActions.sol";
import {RevertHookDispatchActions} from "src/hook/RevertHookDispatchActions.sol";

import {IPermit2} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IPermit2.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";

/// @dev A vault with liquidation escrow may still predate the dripper registry.
function requireLiquidationDripperRegistry(V4Vault vault, address oldHook) view {
    (bool ok, bytes memory data) =
        address(vault).staticcall(abi.encodeCall(vault.liquidationDrippers, (oldHook)));
    require(ok && data.length == 32, "DeployBaseHookUpgrade: redeploy dripper-capable vault first");
}

/// @dev Retire permissions for new collateral while preserving checkpoints for outstanding legacy loans.
function rotateVaultHooks(V4Vault vault, address oldHook, address newHook, address newController) {
    vault.setHookAllowList(newHook, true);
    vault.setLiquidationDripper(newHook, newController);
    vault.setHookAllowList(oldHook, false);
    vault.setTransformer(oldHook, false);
}

/// @notice Deploys the corrected RevertHook stack against the existing funded
/// Base vault. Positions on the old hook remain untouched; the old hook and V4Utils are
/// de-allowlisted from the vault.
/// @dev LIMITATION: the existing vault predates `V4Vault._migrateHookState`, so a range
///      change through V4Utils (`CHANGE_RANGE` via `vault.transform`) on that vault does NOT
///      carry hook automation to the reminted position: the old NFT is drained and deactivated
///      and the new one has no config or triggers until the owner reconfigures it. Only the
///      hook's own auto-range remints self-migrate. Carrying automation across V4Utils remints on
///      Base requires redeploying the vault from this codebase. RUNBOOK TRAP: as soon as a vault
///      built from this codebase is live, a transform that remints a position on the OLD hook
///      reverts while that hook is still allowlisted (it does not implement
///      migrateVaultPosition). This script therefore de-allowlists the old hook (transformer and
///      hookAllowList) and the old V4Utils in the same broadcast as it allowlists the new ones;
///      positions still sitting on the old hook keep trading but can no longer be used as new
///      vault collateral or transformed. Unwind them before or right after the upgrade.
contract DeployBaseHookUpgrade is Script {
    address constant POSITION_MANAGER = 0x7C5f5A4bBd8fD63184577525326123B519429bDc;
    address constant UNIVERSAL_ROUTER = 0x6fF5693b99212Da76ad316178A184AB56D299b43;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address constant ZEROX_ALLOWANCE_HOLDER = 0x0000000000001fF3684f28c67538d4D072C22734;

    address constant ETH = address(0);
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant CHAINLINK_USDC_USD = 0x7e860098F58bBFC8648a4311b374B1D669a2bc6B;
    address constant UNISWAP_V3_USDC_WETH = 0xd0b53D9277642d899DF5C87A3966A349A798F224;

    address constant DEFAULT_ORACLE = 0x94C9bDeDB05358A98d95520205879d438419AB41;
    address constant DEFAULT_VAULT = 0xaf98803a1f43afC14335360e089F6B12947924ED;

    // Old hook stack being replaced. Both are removed from the vault allowlists in the same
    // broadcast that allowlists their replacements (see the RUNBOOK TRAP above). Override via
    // the OLD_HOOK / OLD_V4UTILS env vars; the script refuses to run with a zero address.
    // TODO(deployer): set OLD_HOOK to the RevertHook currently allowlisted on DEFAULT_VAULT.
    address constant OLD_HOOK = address(0);
    // broadcast/DeployV4UtilsBase.s.sol/8453/run-latest.json
    address constant OLD_V4UTILS = 0xb23f54B586a5C02F350d37A696894FdBbA7C1067;

    uint32 constant USDC_MAX_FEED_AGE = 25 hours;
    uint32 constant ORACLE_TWAP_SECONDS = 30 minutes;
    uint16 constant MAX_ORACLE_SOURCE_DIFFERENCE = 200;
    uint16 constant PROTOCOL_FEE_BPS = 100;
    int24 constant MAX_TICKS_FROM_ORACLE = 100;
    uint256 constant MIN_POSITION_VALUE_NATIVE = 0.01 ether;
    uint24 constant ETH_USDC_ROUTE_FEE = 500;
    int24 constant ETH_USDC_ROUTE_TICK_SPACING = 10;
    // WETH is accepted as collateral too and _resolveSwapPool matches token addresses exactly, so
    // WETH/USDC positions need their own route. Base's hookless WETH/USDC v4 liquidity sits in the
    // 0.3% pool; the 0.05% one is roughly 400x shallower and unusable as a route.
    uint24 constant WETH_USDC_ROUTE_FEE = 3000;
    int24 constant WETH_USDC_ROUTE_TICK_SPACING = 60;
    uint256 constant MAX_LOOP = 500_000;

    function run()
        external
        returns (
            LiquidityCalculator liquidityCalculator,
            HookFeeController feeController,
            HookRouteController routeController,
            RevertHookSwapActions swapActions,
            RevertHookPositionActions positionActions,
            RevertHookAutoLeverageActions autoLeverageActions,
            RevertHookAutoLendActions autoLendActions,
            RevertHookMigrationActions migrationActions,
            RevertHook revertHook,
            V4Utils v4Utils
        )
    {
        require(block.chainid == 8453, "DeployBaseHookUpgrade: Base only");

        address deployer = msg.sender;
        V4Oracle oracle = V4Oracle(vm.envOr("EXISTING_V4_ORACLE", DEFAULT_ORACLE));
        V4Vault vault = V4Vault(payable(vm.envOr("EXISTING_V4_VAULT", DEFAULT_VAULT)));
        address zeroXAllowanceHolder = vm.envOr("ZEROX_ALLOWANCE_HOLDER", ZEROX_ALLOWANCE_HOLDER);
        address oldHook = vm.envOr("OLD_HOOK", OLD_HOOK);
        address oldV4Utils = vm.envOr("OLD_V4UTILS", OLD_V4UTILS);

        require(address(oracle).code.length > 0, "DeployBaseHookUpgrade: oracle missing");
        require(address(vault).code.length > 0, "DeployBaseHookUpgrade: vault missing");
        // These immutable contracts cannot acquire the new fee/risk APIs through a hook-only upgrade.
        // Fail before broadcasting any deployments when pointed at an older vault/oracle generation.
        try oracle.hookFeeQuoters(address(0)) returns (address) {} catch {
            revert("DeployBaseHookUpgrade: redeploy net-fee oracle first");
        }
        try vault.liquidationEscrow() returns (LiquidationEscrow) {} catch {
            revert("DeployBaseHookUpgrade: redeploy updated vault first");
        }
        require(oldHook != address(0), "DeployBaseHookUpgrade: OLD_HOOK not set");
        require(oldV4Utils != address(0), "DeployBaseHookUpgrade: OLD_V4UTILS not set");
        requireLiquidationDripperRegistry(vault, oldHook);
        // The old hook must be the one the vault currently trusts; anything else is a typo.
        require(vault.hookAllowList(oldHook), "DeployBaseHookUpgrade: OLD_HOOK not allowlisted on vault");
        require(oldV4Utils.code.length > 0, "DeployBaseHookUpgrade: OLD_V4UTILS has no code");
        require(oracle.owner() == deployer, "DeployBaseHookUpgrade: deployer not oracle owner");
        require(vault.owner() == deployer, "DeployBaseHookUpgrade: deployer not vault owner");
        require(address(oracle.positionManager()) == POSITION_MANAGER, "DeployBaseHookUpgrade: wrong position manager");
        require(vault.asset() == USDC, "DeployBaseHookUpgrade: wrong vault asset");

        vm.startBroadcast();

        liquidityCalculator = new LiquidityCalculator();

        PredictedHookSidecars memory predicted = predictHookSidecars(vm, deployer, vm.getNonce(deployer));

        bytes memory constructorArgs = abi.encode(
            deployer,
            oracle,
            HookFeeController(predicted.feeController),
            HookAuctionController(predicted.auctionController),
            RevertHookPositionActions(predicted.positionActions),
            RevertHookAutoLeverageActions(predicted.autoLeverageActions),
            RevertHookAutoLendActions(predicted.autoLendActions),
            RevertHookMigrationActions(predicted.migrationActions),
            RevertHookDispatchActions(predicted.dispatchActions)
        );
        bytes memory creationCodeWithArgs = abi.encodePacked(type(RevertHook).creationCode, constructorArgs);
        (address expectedHookAddress, bytes32 salt) = _findHookSalt(creationCodeWithArgs);

        feeController = new HookFeeController(expectedHookAddress, deployer, PROTOCOL_FEE_BPS, PROTOCOL_FEE_BPS);
        require(address(feeController) == predicted.feeController, "fee controller address mismatch");

        routeController = new HookRouteController(expectedHookAddress);
        require(address(routeController) == predicted.routeController, "route controller address mismatch");

        swapActions = new RevertHookSwapActions(oracle.poolManager(), feeController, HookAuctionController(predicted.auctionController));
        require(address(swapActions) == predicted.swapActions, "swap actions address mismatch");

        positionActions = new RevertHookPositionActions(
            IPermit2(PERMIT2), oracle, ILiquidityCalculator(liquidityCalculator), routeController, swapActions
        );
        require(address(positionActions) == predicted.positionActions, "position actions address mismatch");

        autoLeverageActions = new RevertHookAutoLeverageActions(
            IPermit2(PERMIT2), oracle, ILiquidityCalculator(liquidityCalculator), routeController, swapActions
        );
        require(address(autoLeverageActions) == predicted.autoLeverageActions, "auto leverage address mismatch");

        autoLendActions = new RevertHookAutoLendActions(
            IPermit2(PERMIT2),
            oracle,
            ILiquidityCalculator(liquidityCalculator),
            feeController,
            routeController,
            swapActions
        );
        require(address(autoLendActions) == predicted.autoLendActions, "auto lend address mismatch");
        migrationActions = new RevertHookMigrationActions(
            IPermit2(PERMIT2), oracle, ILiquidityCalculator(liquidityCalculator), routeController, swapActions
        );
        require(address(migrationActions) == predicted.migrationActions, "migration actions address mismatch");

        HookAuctionController auctionController = new HookAuctionController(expectedHookAddress, oracle.poolManager());
        require(address(auctionController) == predicted.auctionController, "auction controller address mismatch");
        RevertHookDispatchActions dispatchActions = new RevertHookDispatchActions(oracle, positionActions, autoLeverageActions, autoLendActions);
        require(address(dispatchActions) == predicted.dispatchActions, "dispatch actions address mismatch");

        revertHook = new RevertHook{salt: salt}(
            deployer,
            oracle,
            feeController,
            auctionController,
            positionActions,
            autoLeverageActions,
            autoLendActions,
            migrationActions,
            dispatchActions
        );
        require(address(revertHook) == expectedHookAddress, "hook address mismatch");

        revertHook.setMaxTicksFromOracle(MAX_TICKS_FROM_ORACLE);
        revertHook.setMinPositionValueNative(MIN_POSITION_VALUE_NATIVE);
        // Same executor denylist seeding as DeployBase: a bidder must not be able to register the
        // shared router as its executor and hand the discounted fee to all of its traffic.
        auctionController.setExecutorDenied(UNIVERSAL_ROUTER, true);
        routeController.setRoute(ETH, USDC, ETH_USDC_ROUTE_FEE, ETH_USDC_ROUTE_TICK_SPACING, IHooks(address(0)));
        routeController.setRoute(USDC, ETH, ETH_USDC_ROUTE_FEE, ETH_USDC_ROUTE_TICK_SPACING, IHooks(address(0)));
        routeController.setRoute(WETH, USDC, WETH_USDC_ROUTE_FEE, WETH_USDC_ROUTE_TICK_SPACING, IHooks(address(0)));
        routeController.setRoute(USDC, WETH, WETH_USDC_ROUTE_FEE, WETH_USDC_ROUTE_TICK_SPACING, IHooks(address(0)));

        // Use the candidate's Base USDC feed-age configuration on the oracle
        // shared by the existing vault and the replacement hook.
        oracle.setTokenConfig(
            USDC,
            AggregatorV3Interface(CHAINLINK_USDC_USD),
            USDC_MAX_FEED_AGE,
            IUniswapV3Pool(UNISWAP_V3_USDC_WETH),
            USDC,
            ORACLE_TWAP_SECONDS,
            V4Oracle.Mode.CHAINLINK_TWAP_VERIFY,
            MAX_ORACLE_SOURCE_DIFFERENCE
        );

        revertHook.setVault(address(vault));
        revertHook.setAutoLendVault(USDC, vault);
        vault.setTransformer(address(revertHook), true);
        oracle.setHookFeeQuoter(address(revertHook), address(feeController));
        // Loans on the old hook stay in the vault; the oracle must keep pricing them (V4LE-129).
        address legacyQuoter = _registerLegacyHookQuoter(oracle, oldHook, deployer);

        v4Utils =
            new V4Utils(IPositionManager(POSITION_MANAGER), UNIVERSAL_ROUTER, zeroXAllowanceHolder, IPermit2(PERMIT2));
        v4Utils.setVault(address(vault));
        vault.setTransformer(address(v4Utils), true);

        // Retire the old stack in the same batch. Leaving the old hook allowlisted lets a
        // remint on it revert mid-transform and keeps a superseded transformer live against
        // the vault (audit L-09).
        require(oldHook != address(revertHook), "DeployBaseHookUpgrade: OLD_HOOK is the new hook");
        require(oldV4Utils != address(v4Utils), "DeployBaseHookUpgrade: OLD_V4UTILS is the new V4Utils");
        rotateVaultHooks(vault, oldHook, address(revertHook), address(auctionController));
        vault.setTransformer(oldV4Utils, false);

        vm.stopBroadcast();

        console.log("LiquidityCalculator:", address(liquidityCalculator));
        console.log("HookFeeController:", address(feeController));
        console.log("Legacy fee quoter for OLD_HOOK:", legacyQuoter);
        console.log("HookRouteController:", address(routeController));
        console.log("RevertHookSwapActions:", address(swapActions));
        console.log("RevertHookPositionActions:", address(positionActions));
        console.log("RevertHookAutoLeverageActions:", address(autoLeverageActions));
        console.log("RevertHookAutoLendActions:", address(autoLendActions));
        console.log("RevertHook:", address(revertHook));
        console.log("NOTE: existing vault has no remint callback; V4Utils range changes do not migrate hook automation");
        console.log("V4Utils:", address(v4Utils));
        console.log("De-allowlisted old RevertHook (hook + transformer):", oldHook);
        console.log("De-allowlisted old V4Utils (transformer):", oldV4Utils);
    }

    function _hookFlags() private pure returns (uint160) {
        return uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        );
    }

    /// @dev V4LE-129: positions on the old hook keep their loans after the upgrade, and the net-fee oracle
    ///      refuses to value a hooked position whose hook has no registered fee quoter, which would leave
    ///      those loans un-priceable and un-liquidatable. Register one for the old hook: a reviewed quoter
    ///      from OLD_HOOK_FEE_QUOTER when set, otherwise a HookFeeController bound to the old hook with the
    ///      old hook's LP fee (OLD_HOOK_LP_FEE_BPS, read it from the old fee controller) provided the old
    ///      hook exposes the fee-state getters that quoter reads (positionStates, pendingProtocolFees).
    ///      An old hook without them needs a purpose-built quoter; the script refuses to guess.
    function _registerLegacyHookQuoter(V4Oracle oracle, address oldHook, address deployer)
        private
        returns (address quoter)
    {
        quoter = vm.envOr("OLD_HOOK_FEE_QUOTER", address(0));
        if (quoter == address(0)) {
            (bool okStates, bytes memory states) =
                oldHook.staticcall(abi.encodeWithSignature("positionStates(uint256)", uint256(0)));
            (bool okPending, bytes memory pending) =
                oldHook.staticcall(abi.encodeWithSignature("pendingProtocolFees(uint256)", uint256(0)));
            require(
                okStates && states.length == 8 * 32 && okPending && pending.length == 2 * 32,
                "DeployBaseHookUpgrade: OLD_HOOK lacks the fee-state getters; set OLD_HOOK_FEE_QUOTER"
            );
            uint16 oldLpFeeBps = uint16(vm.envUint("OLD_HOOK_LP_FEE_BPS"));
            quoter = address(new HookFeeController(oldHook, deployer, oldLpFeeBps, 0));
        }
        oracle.setHookFeeQuoter(oldHook, quoter);
        require(oracle.hookFeeQuoters(oldHook) == quoter, "DeployBaseHookUpgrade: legacy quoter not registered");
    }

    function _findHookSalt(bytes memory creationCodeWithArgs) private view returns (address hookAddress, bytes32 salt) {
        uint160 flags = _hookFlags() & Hooks.ALL_HOOK_MASK;
        for (uint256 i; i < MAX_LOOP; i++) {
            salt = bytes32(i);
            hookAddress = address(
                uint160(
                    uint256(
                        keccak256(
                            abi.encodePacked(bytes1(0xFF), CREATE2_DEPLOYER, salt, keccak256(creationCodeWithArgs))
                        )
                    )
                )
            );
            if (uint160(hookAddress) & Hooks.ALL_HOOK_MASK == flags && hookAddress.code.length == 0) {
                return (hookAddress, salt);
            }
        }
        revert("DeployBaseHookUpgrade: could not find hook salt");
    }
}
