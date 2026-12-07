// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V4Oracle} from "src/oracle/V4Oracle.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {V4OracleChainlinkNormalizationTest} from "./V4OracleChainlinkNormalization.t.sol";

import {SqrtPriceQuote} from "src/oracle/interfaces/IV4Oracle.sol";

import {MutableChainlinkFeed} from "test/oracle/support/OracleMocks.sol";

contract OraclePrecisionHarness is V4Oracle {
    constructor(IPositionManager manager, address reference_) V4Oracle(manager, reference_, address(0xdead)) {}
    function sqrtRatio(uint256 num, uint256 den) external pure returns (uint256) {
        return _sqrtPriceFromRatio(num, den);
    }
}

contract V4OraclePricePrecisionTest is V4OracleChainlinkNormalizationTest {
    function testV4LE511_SubQ96RawFeedPriceRetainsPrecision() public {
        // Raw price 10^-30 after normalizing the 12-decimal token unit gap.
        _configure(address(token), new MutableChainlinkFeed(1, 18));
        assertEq(oracle.getPoolSqrtPriceX96(address(token), address(referenceToken)), Q96 / 1e15);
    }

    function testV4LE509_FuzzValuesAtFinalQuotePrecision(uint64 amount, uint64 numerator, uint64 denominator) public pure {
        if (denominator == 0) return;
        uint256 n = uint256(amount) * numerator * numerator;
        uint256 d = uint256(denominator) * denominator;
        assertEq(SqrtPriceQuote.value(amount, numerator, denominator, false), n / d);
        assertEq(SqrtPriceQuote.value(amount, numerator, denominator, true), Math.ceilDiv(n, d));
    }

    function testV4LE1146_ScaleBeforeTakingSquareRoot() public {
        OraclePrecisionHarness h = new OraclePrecisionHarness(positionManager, address(referenceToken));
        assertEq(h.sqrtRatio(3, Q96), Math.sqrt(3 * Q96));
    }
}
