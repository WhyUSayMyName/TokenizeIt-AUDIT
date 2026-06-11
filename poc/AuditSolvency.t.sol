// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.34;

import "../lib/forge-std/src/Test.sol";
import "../contracts/factories/TokenProxyFactory.sol";
import "../contracts/factories/CoinvestedPositionCloneFactory.sol";
import "../contracts/factories/DistributionCloneFactory.sol";
import "../contracts/CoinvestedPosition.sol";
import "../contracts/Distribution.sol";
import "../contracts/GlobalTokenExitRegistry.sol";
import "./resources/FakePaymentToken.sol";
import "./resources/CloneCreators.sol";

/// Audit probe: solvency / conservation invariants on the value-bearing new contracts.
contract AuditSolvencyTest is Test {
    address constant ADMIN = address(0xA11CE);
    address constant OWNER = address(0x0E0E);
    address constant LEAD_A = address(0x1EAD0A);
    address constant LEAD_B = address(0x1EAD0B);
    address constant LEAD_C = address(0x1EAD0C);
    address constant BUYER = address(0xB0B);
    address constant TF = address(0xF0);

    AllowList allowList;
    IFeeSettingsV2 feeSettings;
    Token token;
    TokenProxyFactory tokenFactory;
    FakePaymentToken eurc; // 6 decimals

    CoinvestedPosition position;
    CoinvestedPositionCloneFactory cpFactory;
    GlobalTokenExitRegistry registry;

    uint32 constant CARRY_10 = type(uint32).max / 10;
    uint32 constant CARRY_25 = type(uint32).max / 4;
    uint32 constant CARRY_5 = type(uint32).max / 20;

    function setUp() public {
        allowList = createAllowList(TF, ADMIN);
        // SECONDARY_MARKET fee = 1% (4th positional -> privateOffer/secondary numerator)
        feeSettings = createFeeSettings(TF, ADMIN, buildFeeTypes(0, 0, 100, ADMIN, ADMIN, ADMIN));

        eurc = new FakePaymentToken(0, 6);
        vm.prank(ADMIN);
        allowList.set(address(eurc), TRUSTED_CURRENCY);

        address tokenLogic = address(new Token(TF));
        tokenFactory = new TokenProxyFactory(tokenLogic);
        token = Token(tokenFactory.createTokenProxy(0, TF, feeSettings, ADMIN, allowList, 0, "T", "T"));
        vm.startPrank(ADMIN);
        token.grantRole(token.MINTALLOWER_ROLE(), ADMIN);
        vm.stopPrank();

        registry = new GlobalTokenExitRegistry(TF);

        CoinvestedPosition logic = new CoinvestedPosition(TF);
        cpFactory = new CoinvestedPositionCloneFactory(address(logic));

        LeadInvestor[] memory leads = new LeadInvestor[](3);
        leads[0] = LeadInvestor(LEAD_A, CARRY_10, 0);
        leads[1] = LeadInvestor(LEAD_B, CARRY_25, 0);
        leads[2] = LeadInvestor(LEAD_C, CARRY_5, 0);

        CoinvestedPositionInitializerArguments memory args = CoinvestedPositionInitializerArguments({
            owner: OWNER,
            leadInvestors: leads,
            basePrice: 100e6, // 100 EURC per token
            baseCurrency: IERC20(address(eurc)),
            token: token,
            lockedUntil: 1, // opt out of timelock
            tokenExitRegistry: registry
        });
        position = CoinvestedPosition(cpFactory.createCoinvestedPositionClone(bytes32(0), TF, args));

        // fund the position with a big token inventory
        vm.prank(ADMIN);
        token.mint(address(position), 1_000_000e18);

        // set sale price (200 EURC) and unpause
        vm.startPrank(OWNER);
        position.setCurrency(IERC20(address(eurc)), 100e6, 200e6);
        position.unpause();
        vm.stopPrank();
    }

    function _creditSum() internal view returns (uint256) {
        uint256 s = position.coinvestorCredit(IERC20(address(eurc)));
        for (uint256 i = 0; i < 3; i++) {
            s += position.leadInvestorCredit(i, IERC20(address(eurc)));
        }
        return s;
    }

    /// Solvency invariant: after any sequence of buys, the sum of all pull-credits in `eurc`
    /// must equal the eurc held by the position. If credits ever exceed the balance, some
    /// recipient's withdrawal is unbacked -> stuck/insolvent.
    function testFuzz_SolvencyAfterBuys(uint256[8] memory rawAmounts) public {
        for (uint256 i = 0; i < rawAmounts.length; i++) {
            uint256 amount = bound(rawAmounts[i], 1e15, 1000e18); // 0.001 .. 1000 tokens
            uint256 cost = (amount * position.tokenPrice() + (10 ** token.decimals() - 1)) / (10 ** token.decimals());
            eurc.mint(BUYER, cost);
            vm.startPrank(BUYER);
            eurc.approve(address(position), cost);
            position.buy(amount, cost, BUYER);
            vm.stopPrank();

            // invariant
            assertEq(_creditSum(), eurc.balanceOf(address(position)), "credits != balance (insolvent)");
        }

        // Everyone must be able to fully withdraw -> no funds locked
        for (uint256 i = 0; i < 3; i++) {
            uint256 c = position.leadInvestorCredit(i, IERC20(address(eurc)));
            if (c != 0) {
                (address acct, , ) = position.leadInvestors(i);
                vm.prank(acct);
                position.withdrawAsLeadInvestor(i, IERC20(address(eurc)), acct);
            }
        }
        if (position.coinvestorCredit(IERC20(address(eurc))) != 0) {
            vm.prank(OWNER);
            position.withdrawAsCoinvestor(IERC20(address(eurc)), OWNER);
        }
        assertEq(eurc.balanceOf(address(position)), 0, "residual eurc stuck after full withdrawal");
    }
}
