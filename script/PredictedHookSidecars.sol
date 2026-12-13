// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.30;

import {Vm} from "forge-std/Vm.sol";

struct PredictedHookSidecars {
    address feeController;
    address routeController;
    address swapActions;
    address positionActions;
    address autoLeverageActions;
    address autoLendActions;
    address migrationActions;
    address auctionController;
    address dispatchActions;
}

function predictHookSidecars(Vm vm, address deployer, uint64 nonce) pure returns (PredictedHookSidecars memory predicted) {
    predicted.feeController = vm.computeCreateAddress(deployer, nonce);
    predicted.routeController = vm.computeCreateAddress(deployer, nonce + 1);
    predicted.swapActions = vm.computeCreateAddress(deployer, nonce + 2);
    predicted.positionActions = vm.computeCreateAddress(deployer, nonce + 3);
    predicted.autoLeverageActions = vm.computeCreateAddress(deployer, nonce + 4);
    predicted.autoLendActions = vm.computeCreateAddress(deployer, nonce + 5);
    predicted.migrationActions = vm.computeCreateAddress(deployer, nonce + 6);
    predicted.auctionController = vm.computeCreateAddress(deployer, nonce + 7);
    predicted.dispatchActions = vm.computeCreateAddress(deployer, nonce + 8);
}
