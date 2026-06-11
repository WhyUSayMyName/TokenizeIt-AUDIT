// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.34;

import "../lib/forge-std/src/Test.sol";
import "../contracts/factories/TokenProxyFactory.sol";
import "../contracts/factories/DistributionCloneFactory.sol";
import "../contracts/Distribution.sol";
import "./resources/FakePaymentToken.sol";
import "./resources/CloneCreators.sol";

/// Audit probe: Distribution conservation & solvency under reassign + claim.
contract AuditConservationTest is Test {
    address constant ADMIN = address(0xA11CE);
    address constant OWNER = address(0x0E0E);
    address constant A = address(0xAA);
    address constant B = address(0xBB);
    address constant C = address(0xCC);
    address constant TF = address(0xF0);

    uint256 constant SUP_A = 600e18;
    uint256 constant SUP_B = 300e18;
    uint256 constant SUP_C = 100e18;
    uint256 constant TOTAL_SUP = SUP_A + SUP_B + SUP_C;
    uint256 constant PRICE = 200_000; // 200 USDC(6) per 1000 tokens
    uint256 constant FUND = (TOTAL_SUP * PRICE) / 1e18; // exact gross total

    AllowList allowList;
    FakePaymentToken currency;
    Token token;
    DistributionCloneFactory factory;
    Distribution dist;
    uint256 snapshotId;
    uint64 lockedUntil;

    function setUp() public {
        lockedUntil = uint64(block.timestamp + 31 days);
        allowList = createAllowList(TF, ADMIN);
        currency = new FakePaymentToken(0, 6);
        vm.prank(ADMIN);
        allowList.set(address(currency), TRUSTED_CURRENCY);

        address tokenLogic = address(new Token(TF));
        TokenProxyFactory tf = new TokenProxyFactory(tokenLogic);
        IFeeSettingsV2 fs = createFeeSettings(TF, ADMIN, buildFeeTypes(0, 0, 100, ADMIN, ADMIN, ADMIN)); // 1% DIST fee
        token = Token(tf.createTokenProxy(0, TF, fs, ADMIN, allowList, 0, "D", "D"));

        vm.startPrank(ADMIN);
        token.grantRole(token.MINTALLOWER_ROLE(), ADMIN);
        token.mint(A, SUP_A);
        token.mint(B, SUP_B);
        token.mint(C, SUP_C);
        snapshotId = token.createSnapshot();
        vm.stopPrank();

        Distribution logic = new Distribution(TF);
        factory = new DistributionCloneFactory(address(logic));

        DistributionInitializerArguments memory args = DistributionInitializerArguments({
            owner: OWNER,
            token: token,
            snapshotId: snapshotId,
            currency: IERC20(address(currency)),
            pricePerToken: PRICE,
            lockedUntil: lockedUntil,
            initialReassignments: new Reassignment[](0)
        });
        address clone = factory.predictCloneAddress(bytes32(0), TF, args);
        currency.mint(address(0x9999), FUND);
        vm.prank(address(0x9999));
        currency.approve(clone, FUND);
        dist = Distribution(factory.createDistributionClone(bytes32(0), TF, address(0x9999), args, FUND));
    }

    /// Conservation: total gross eligibility is invariant under reassign, and the contract is
    /// never insolvent — every holder can claim, and total currency that leaves the contract
    /// (net + fees) never exceeds the funded amount.
    function testFuzz_ConservationUnderReassign(uint256 r1, uint256 r2) public {
        // gross eligibility before any action
        uint256 g0 = _grossAll();
        assertEq(g0, FUND, "initial gross != funded");

        vm.warp(lockedUntil + 1); // unlock reassign

        // reassign a fuzzed slice from A->B and from B->C, bounded by current eligibility
        uint256 amt1 = bound(r1, 0, _gross(A));
        if (amt1 > 0) {
            vm.prank(OWNER);
            dist.reassign(A, B, amt1);
        }
        uint256 amt2 = bound(r2, 0, _gross(B));
        if (amt2 > 0) {
            vm.prank(OWNER);
            dist.reassign(B, C, amt2);
        }

        // gross conserved
        assertEq(_grossAll(), g0, "reassign changed total gross");

        // all three claim; track currency leaving the contract
        uint256 balBefore = currency.balanceOf(address(dist));
        _claim(A);
        _claim(B);
        _claim(C);
        uint256 leftContract = balBefore - currency.balanceOf(address(dist));

        // solvency: never pay out more than was funded
        assertLe(leftContract, FUND, "paid out more than funded (insolvent)");

        // no double claim: a second claim by anyone reverts
        vm.expectRevert();
        vm.prank(A);
        dist.claim(A, 0);
    }

    function _gross(address h) internal view returns (uint256) {
        // gross = balanceAt*price/dec + extraCredit - paidOut ; reconstruct via eligible()+fee is messy,
        // so use the public mappings + snapshot read.
        uint256 base = (token.balanceOfAt(h, snapshotId) * PRICE) / 1e18;
        return base + dist.extraCredit(h) - dist.paidOut(h);
    }

    function _grossAll() internal view returns (uint256) {
        return _gross(A) + _gross(B) + _gross(C);
    }

    function _claim(address h) internal {
        if (_gross(h) == 0) return;
        vm.prank(h);
        dist.claim(h, 0);
    }
}
