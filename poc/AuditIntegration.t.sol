// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.34;

import "../lib/forge-std/src/Test.sol";
import "../contracts/factories/TokenProxyFactory.sol";
import "../contracts/factories/CoinvestedPositionCloneFactory.sol";
import "../contracts/factories/DistributionCloneFactory.sol";
import "../contracts/factories/ExitCloneFactory.sol";
import "../contracts/factories/TimeLockCloneFactory.sol";
import "../contracts/CoinvestedPosition.sol";
import "../contracts/Distribution.sol";
import "../contracts/Exit.sol";
import "../contracts/TimeLock.sol";
import "../contracts/GlobalTokenExitRegistry.sol";
import "./resources/FakePaymentToken.sol";
import "./resources/CloneCreators.sol";

/// Audit probe: cross-contract integration invariants.
contract AuditIntegrationTest is Test {
    address constant ADMIN = address(0xA11CE);
    address constant OWNER = address(0x0E0E);
    address constant LEAD_A = address(0x1EAD0A);
    address constant LEAD_B = address(0x1EAD0B);
    address constant BUYER = address(0xB0B);
    address constant PROVIDER = address(0x9999);
    address constant RECIPIENT = address(0x4EC1);
    address constant TF = address(0xF0);

    uint32 constant CARRY_10 = type(uint32).max / 10;
    uint32 constant CARRY_5 = type(uint32).max / 20;

    AllowList allowList;
    IFeeSettingsV2 feeSettings;
    Token token;
    TokenProxyFactory tokenFactory;
    FakePaymentToken eurc; // 6 dec

    CoinvestedPositionCloneFactory cpFactory;
    DistributionCloneFactory distFactory;
    ExitCloneFactory exitFactory;
    TimeLockCloneFactory tlFactory;
    GlobalTokenExitRegistry registry;

    function setUp() public {
        allowList = createAllowList(TF, ADMIN);
        feeSettings = createFeeSettings(TF, ADMIN, buildFeeTypes(0, 0, 0, ADMIN, ADMIN, ADMIN));
        eurc = new FakePaymentToken(0, 6);
        vm.prank(ADMIN);
        allowList.set(address(eurc), TRUSTED_CURRENCY);

        address tokenLogic = address(new Token(TF));
        tokenFactory = new TokenProxyFactory(tokenLogic);
        token = Token(tokenFactory.createTokenProxy(0, TF, feeSettings, ADMIN, allowList, 0, "T", "T"));
        vm.startPrank(ADMIN);
        token.grantRole(token.MINTALLOWER_ROLE(), ADMIN);
        vm.stopPrank();

        cpFactory = new CoinvestedPositionCloneFactory(address(new CoinvestedPosition(TF)));
        distFactory = new DistributionCloneFactory(address(new Distribution(TF)));
        exitFactory = new ExitCloneFactory(address(new Exit(TF)));
        tlFactory = new TimeLockCloneFactory(address(new TimeLock(TF)));
        registry = new GlobalTokenExitRegistry(TF);
    }

    function _deployPosition(uint256 basePrice) internal returns (CoinvestedPosition) {
        LeadInvestor[] memory leads = new LeadInvestor[](2);
        leads[0] = LeadInvestor(LEAD_A, CARRY_10, 0);
        leads[1] = LeadInvestor(LEAD_B, CARRY_5, 0);
        CoinvestedPositionInitializerArguments memory args = CoinvestedPositionInitializerArguments({
            owner: OWNER,
            leadInvestors: leads,
            basePrice: basePrice,
            baseCurrency: IERC20(address(eurc)),
            token: token,
            lockedUntil: 1,
            tokenExitRegistry: registry
        });
        return CoinvestedPosition(cpFactory.createCoinvestedPositionClone(bytes32(uint256(11)), TF, args));
    }

    function _deployDist(uint256 snapId, uint256 price, uint256 funding) internal returns (Distribution) {
        DistributionInitializerArguments memory args = DistributionInitializerArguments({
            owner: OWNER,
            token: token,
            snapshotId: snapId,
            currency: IERC20(address(eurc)),
            pricePerToken: price,
            lockedUntil: uint64(block.timestamp + 31 days),
            initialReassignments: new Reassignment[](0)
        });
        address clone = distFactory.predictCloneAddress(bytes32(uint256(12)), TF, args);
        eurc.mint(PROVIDER, funding);
        vm.prank(PROVIDER);
        eurc.approve(clone, funding);
        return Distribution(distFactory.createDistributionClone(bytes32(uint256(12)), TF, PROVIDER, args, funding));
    }

    /// Cross-contract delta isolation: a CoinvestedPosition that first sells tokens via buy()
    /// (credits in eurc) and then claims a same-currency dividend via claimDistribution must keep
    /// the two credit sources separate, stay solvent, and let every recipient withdraw in full.
    function testFuzz_PositionBuyThenSameCurrencyDistribution(
        uint256 tokenAmtSeed,
        uint256 salePriceSeed,
        uint256 buyFracSeed,
        uint256 distPriceSeed
    ) public {
        uint256 tokenAmount = bound(tokenAmtSeed, 10e18, 1000e18);
        uint256 salePrice = bound(salePriceSeed, 1e6, 500e6); // eurc per token (sale)
        uint256 distPrice = bound(distPriceSeed, 1e6, 50e6); // eurc per token (dividend)

        CoinvestedPosition pos = _deployPosition(100e6);
        vm.prank(ADMIN);
        token.mint(address(pos), tokenAmount);

        // snapshot AFTER position holds the tokens -> position is the sole dividend-eligible holder
        vm.prank(ADMIN);
        uint256 snapId = token.createSnapshot();

        // fund a Distribution exactly for the position's share (sole holder)
        uint256 funding = (tokenAmount * distPrice) / 1e18;
        vm.assume(funding > 0);
        Distribution dist = _deployDist(snapId, distPrice, funding);

        // open the position for selling
        vm.startPrank(OWNER);
        pos.setCurrency(IERC20(address(eurc)), 100e6, salePrice);
        pos.unpause();
        vm.stopPrank();

        // BUYER buys a fraction of the inventory -> credits buy-proceeds in eurc
        uint256 buyAmount = bound(buyFracSeed, 1e18, tokenAmount);
        uint256 cost = (buyAmount * salePrice + (1e18 - 1)) / 1e18;
        eurc.mint(BUYER, cost);
        vm.startPrank(BUYER);
        eurc.approve(address(pos), cost);
        pos.buy(buyAmount, cost, BUYER);
        vm.stopPrank();

        uint256 buyProceeds = eurc.balanceOf(address(pos)); // all on the contract as credit

        // now claim the same-currency dividend; delta isolation must add ONLY the dividend
        vm.prank(OWNER);
        pos.claimDistribution(dist, 0);

        uint256 dividend = eurc.balanceOf(address(pos)) - buyProceeds;
        assertEq(dividend, funding, "position did not receive its full dividend");

        // Solvency: every credit in eurc sums to the contract balance.
        IERC20 ec = IERC20(address(eurc));
        uint256 sum = pos.coinvestorCredit(ec) +
            pos.leadInvestorCredit(0, ec) +
            pos.leadInvestorCredit(1, ec);
        assertEq(sum, eurc.balanceOf(address(pos)), "credits != balance after buy+distribution");

        // Everyone fully withdraws -> nothing stuck.
        if (pos.leadInvestorCredit(0, ec) != 0) {
            vm.prank(LEAD_A);
            pos.withdrawAsLeadInvestor(0, ec, LEAD_A);
        }
        if (pos.leadInvestorCredit(1, ec) != 0) {
            vm.prank(LEAD_B);
            pos.withdrawAsLeadInvestor(1, ec, LEAD_B);
        }
        vm.prank(OWNER);
        pos.withdrawAsCoinvestor(ec, OWNER);
        assertEq(eurc.balanceOf(address(pos)), 0, "residual eurc stuck after full withdrawal");
    }

    /// TimeLock chain: a TimeLock holding tokens can (a) claim a dividend and forward it before the
    /// lock, (b) exit its whole balance via a registered Exit before the lock, while (c) drain stays
    /// blocked until lockedUntil. Verifies value conservation across the three contracts.
    function testTimeLockDistributionAndExitChain() public {
        uint64 lockedUntil = uint64(block.timestamp + 60 days);
        TimeLock tl = TimeLock(
            tlFactory.createTimeLockClone(bytes32(uint256(21)), TF, OWNER, lockedUntil, registry)
        );

        uint256 tokenAmount = 200e18;
        vm.prank(ADMIN);
        token.mint(address(tl), tokenAmount);

        // snapshot -> TimeLock is the sole holder
        vm.prank(ADMIN);
        uint256 snapId = token.createSnapshot();

        // Distribution: dividend of 10 eurc per token
        uint256 distPrice = 10e6;
        uint256 distFunding = (tokenAmount * distPrice) / 1e18;
        Distribution dist = _deployDist(snapId, distPrice, distFunding);

        // (a) claim dividend before lock -> forwarded to RECIPIENT
        vm.prank(OWNER);
        tl.claimDistribution(dist, RECIPIENT, 0);
        assertEq(eurc.balanceOf(RECIPIENT), distFunding, "dividend not forwarded in full");
        assertEq(token.balanceOf(address(tl)), tokenAmount, "claiming dividend must not move tokens");

        // (c) drain blocked before lock
        vm.expectRevert(TimeLockNotExpired.selector);
        vm.prank(OWNER);
        tl.drain(IERC20(address(token)), RECIPIENT);

        // Register an Exit at 50 eurc per token, fully funded
        uint256 exitPrice = 50e6;
        uint256 exitFunding = (tokenAmount * exitPrice) / 1e18;
        ExitInitializerArguments memory eargs = ExitInitializerArguments({
            owner: OWNER,
            token: token,
            currency: IERC20(address(eurc)),
            pricePerToken: exitPrice,
            lockedUntil: uint64(block.timestamp + 30 days),
            referenceCurrencies: new IERC20[](0),
            referenceToExitRates: new uint256[](0)
        });
        address exitClone = exitFactory.predictCloneAddress(bytes32(uint256(22)), TF, eargs);
        eurc.mint(PROVIDER, exitFunding);
        vm.prank(PROVIDER);
        eurc.approve(exitClone, exitFunding);
        Exit exit = Exit(exitFactory.createExitClone(bytes32(uint256(22)), TF, PROVIDER, eargs, exitFunding));
        vm.prank(ADMIN);
        registry.setExit(token, exit);

        // (b) exit the whole balance before lock -> proceeds to RECIPIENT, tokens leave the TimeLock
        uint256 recipBefore = eurc.balanceOf(RECIPIENT);
        vm.prank(OWNER);
        tl.claimExit(token, RECIPIENT, 0);
        assertEq(eurc.balanceOf(RECIPIENT) - recipBefore, exitFunding, "exit proceeds wrong");
        assertEq(token.balanceOf(address(tl)), 0, "tokens did not leave TimeLock on exit");
        assertEq(token.balanceOf(address(exit)), tokenAmount, "exit did not receive tokens");

        // RECIPIENT got dividend + exit; conservation across the chain
        assertEq(eurc.balanceOf(RECIPIENT), distFunding + exitFunding, "total forwarded mismatch");
    }
}
