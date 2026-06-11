// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.34;

import "../lib/forge-std/src/Test.sol";
import "../contracts/factories/TokenProxyFactory.sol";
import "../contracts/factories/CoinvestedPositionCloneFactory.sol";
import "../contracts/factories/ExitCloneFactory.sol";
import "../contracts/CoinvestedPosition.sol";
import "../contracts/Exit.sol";
import "../contracts/GlobalTokenExitRegistry.sol";
import "./resources/FakePaymentToken.sol";
import "./resources/CloneCreators.sol";

/// Audit probe: cross-currency claimExit. Position currency = EURc (6 dec), exit currency = EURe (18 dec),
/// with a registered referenceToExitRate. Independently recompute the carry split and assert solvency.
contract AuditExitCrossCurrencyTest is Test {
    address constant ADMIN = address(0xA11CE);
    address constant OWNER = address(0x0E0E);
    address constant LEAD_A = address(0x1EAD0A);
    address constant LEAD_B = address(0x1EAD0B);
    address constant PROVIDER = address(0x9999);
    address constant TF = address(0xF0);

    uint32 constant CARRY_10 = type(uint32).max / 10;
    uint32 constant CARRY_5 = type(uint32).max / 20;

    AllowList allowList;
    IFeeSettingsV2 feeSettings;
    Token token;
    TokenProxyFactory tokenFactory;
    FakePaymentToken eurc; // 6 dec  -> position currency
    FakePaymentToken eure; // 18 dec -> exit currency

    CoinvestedPositionCloneFactory cpFactory;
    ExitCloneFactory exitFactory;
    GlobalTokenExitRegistry registry;

    function setUp() public {
        allowList = createAllowList(TF, ADMIN);
        feeSettings = createFeeSettings(TF, ADMIN, buildFeeTypes(0, 0, 0, ADMIN, ADMIN, ADMIN)); // all fees 0
        eurc = new FakePaymentToken(0, 6);
        eure = new FakePaymentToken(0, 18);
        vm.startPrank(ADMIN);
        allowList.set(address(eurc), TRUSTED_CURRENCY);
        allowList.set(address(eure), TRUSTED_CURRENCY);
        vm.stopPrank();

        address tokenLogic = address(new Token(TF));
        tokenFactory = new TokenProxyFactory(tokenLogic);
        token = Token(tokenFactory.createTokenProxy(0, TF, feeSettings, ADMIN, allowList, 0, "T", "T"));
        vm.startPrank(ADMIN);
        token.grantRole(token.MINTALLOWER_ROLE(), ADMIN);
        vm.stopPrank();

        cpFactory = new CoinvestedPositionCloneFactory(address(new CoinvestedPosition(TF)));
        exitFactory = new ExitCloneFactory(address(new Exit(TF)));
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
        return CoinvestedPosition(cpFactory.createCoinvestedPositionClone(bytes32(uint256(1)), TF, args));
    }

    function _deployExit(uint256 exitPrice, uint256 rate, uint256 funding) internal returns (Exit) {
        IERC20[] memory refs = new IERC20[](1);
        refs[0] = IERC20(address(eurc));
        uint256[] memory rates = new uint256[](1);
        rates[0] = rate;
        ExitInitializerArguments memory args = ExitInitializerArguments({
            owner: OWNER,
            token: token,
            currency: IERC20(address(eure)),
            pricePerToken: exitPrice,
            lockedUntil: uint64(block.timestamp + 30 days),
            referenceCurrencies: refs,
            referenceToExitRates: rates
        });
        address clone = exitFactory.predictCloneAddress(bytes32(uint256(2)), TF, args);
        eure.mint(PROVIDER, funding);
        vm.prank(PROVIDER);
        eure.approve(clone, funding);
        return Exit(exitFactory.createExitClone(bytes32(uint256(2)), TF, PROVIDER, args, funding));
    }

    function testFuzz_CrossCurrencyExitSplit(
        uint256 tokenAmtSeed,
        uint256 basePriceSeed,
        uint256 exitPriceSeed,
        uint256 rateSeed
    ) public {
        uint256 tokenAmount = bound(tokenAmtSeed, 1e18, 1000e18);
        uint256 basePrice = bound(basePriceSeed, 1e6, 1000e6); // EURc per token
        uint256 exitPrice = bound(exitPriceSeed, 1e18, 2000e18); // EURe per token
        uint256 rate = bound(rateSeed, 5e17, 2e18); // EURe bits per 1 EURc (ref decimals = 6)

        CoinvestedPosition pos = _deployPosition(basePrice);
        vm.prank(ADMIN);
        token.mint(address(pos), tokenAmount);

        uint256 received = (tokenAmount * exitPrice) / 1e18; // EURe the exit will pay (fee = 0)
        Exit exit = _deployExit(exitPrice, rate, received);

        vm.prank(ADMIN);
        registry.setExit(token, exit);

        // ── independent recomputation of the split ──
        uint256 effectiveBasePrice = (basePrice * rate) / 1e6; // EURe per token
        uint256 basePortion = (effectiveBasePrice * tokenAmount) / 1e18;
        uint256 profit = received > basePortion ? received - basePortion : 0;
        uint256 expectedCarryA = (uint256(CARRY_10) * profit) / type(uint32).max;
        uint256 expectedCarryB = (uint256(CARRY_5) * profit) / type(uint32).max;
        uint256 expectedCoinvestor = received - expectedCarryA - expectedCarryB;

        // claimExit (cross-currency, rate path -> _basePrice arg ignored)
        vm.prank(OWNER);
        pos.claimExit(0, 0);

        IERC20 ec = IERC20(address(eure));
        uint256 cA = pos.leadInvestorCredit(0, ec);
        uint256 cB = pos.leadInvestorCredit(1, ec);
        uint256 cCo = pos.coinvestorCredit(ec);

        // 1) split matches independent recomputation
        assertEq(cA, expectedCarryA, "lead A carry mismatch");
        assertEq(cB, expectedCarryB, "lead B carry mismatch");
        assertEq(cCo, expectedCoinvestor, "coinvestor share mismatch");

        // 2) solvency: all credits sum to received == contract eure balance
        assertEq(cA + cB + cCo, received, "credits != received");
        assertEq(eure.balanceOf(address(pos)), received, "balance != received");

        // 3) everyone can fully withdraw -> nothing stuck
        if (cA != 0) {
            vm.prank(LEAD_A);
            pos.withdrawAsLeadInvestor(0, ec, LEAD_A);
        }
        if (cB != 0) {
            vm.prank(LEAD_B);
            pos.withdrawAsLeadInvestor(1, ec, LEAD_B);
        }
        vm.prank(OWNER);
        pos.withdrawAsCoinvestor(ec, OWNER);
        assertEq(eure.balanceOf(address(pos)), 0, "residual eure stuck");
    }
}
