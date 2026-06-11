// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.34;

import "../lib/forge-std/src/Test.sol";
import "../contracts/factories/VestingCloneFactory.sol";
import "./resources/ERC20MintableByAnyone.sol";

/// Handler that drives Vesting through random create/release/stop/pause with time travel.
/// All plans target a single beneficiary so `token.balanceOf(beneficiary)` == total ever released.
contract VestingHandler is Test {
    Vesting public vesting;
    ERC20MintableByAnyone public token;
    address public manager;
    address public constant BENEFICIARY = address(0xBEEF);

    uint64[] public ids;
    /// Sum of allocations granted via createVesting (NOT pause-spawned splits).
    uint256 public granted;

    constructor(Vesting _vesting, ERC20MintableByAnyone _token, address _manager) {
        vesting = _vesting;
        token = _token;
        manager = _manager;
    }

    function idCount() external view returns (uint256) {
        return ids.length;
    }

    function _pick(uint256 seed) internal view returns (uint64 id, bool ok) {
        if (ids.length == 0) return (0, false);
        return (ids[seed % ids.length], true);
    }

    function create(uint256 allocSeed, uint64 startSeed, uint64 cliffSeed, uint64 durSeed) external {
        uint256 alloc = bound(allocSeed, 1, 1e30);
        uint64 start = uint64(bound(startSeed, block.timestamp, block.timestamp + 5 days));
        uint64 cliff = uint64(bound(cliffSeed, 0, 30 days));
        uint64 duration = uint64(bound(durSeed, 1, 100 days));
        vm.prank(manager);
        try vesting.createVesting(alloc, BENEFICIARY, start, cliff, duration, true) returns (uint64 id) {
            ids.push(id);
            granted += alloc;
        } catch {}
    }

    function release(uint256 idSeed, uint64 warpSeed) external {
        (uint64 id, bool ok) = _pick(idSeed);
        if (!ok) return;
        vm.warp(block.timestamp + bound(warpSeed, 0, 40 days));
        vm.prank(BENEFICIARY);
        try vesting.release(id) {} catch {}
    }

    function stop(uint256 idSeed, uint64 endSeed) external {
        (uint64 id, bool ok) = _pick(idSeed);
        if (!ok) return;
        uint64 endTime = uint64(bound(endSeed, block.timestamp, block.timestamp + 200 days));
        vm.prank(manager);
        try vesting.stopVesting(id, endTime) {} catch {}
    }

    function pause(uint256 idSeed, uint64 endSeed, uint64 newStartSeed) external {
        (uint64 id, bool ok) = _pick(idSeed);
        if (!ok) return;
        uint64 endTime = uint64(bound(endSeed, block.timestamp + 1, block.timestamp + 200 days));
        uint64 newStart = uint64(bound(newStartSeed, endTime + 1, endTime + 400 days));
        vm.prank(manager);
        try vesting.pauseVesting(id, endTime, newStart) returns (uint64 newId) {
            ids.push(newId); // split, not a new grant -> granted unchanged
        } catch {}
    }
}

contract AuditVestingInvariantTest is Test {
    address constant TF = address(0xF0);
    address constant MANAGER = address(0x7);

    Vesting vesting;
    ERC20MintableByAnyone token;
    VestingHandler handler;

    function setUp() public {
        token = new ERC20MintableByAnyone("t", "t");
        Vesting impl = new Vesting(TF);
        VestingCloneFactory factory = new VestingCloneFactory(address(impl));
        vesting = Vesting(factory.createVestingClone(0, TF, MANAGER, address(token)));

        handler = new VestingHandler(vesting, token, MANAGER);

        targetContract(address(handler));
    }

    /// Anti-inflation: the vesting contract can never mint to the beneficiary more than the
    /// total allocation the manager granted. Pause/stop only split or shrink, never inflate.
    function invariant_noInflation() public view {
        assertLe(
            token.balanceOf(handler.BENEFICIARY()),
            handler.granted(),
            "INFLATION: minted to beneficiary exceeds granted allocation"
        );
    }

    /// Per-plan: released never exceeds the plan's (possibly shrunk) allocation.
    function invariant_perPlanReleasedLeAllocation() public view {
        uint256 n = handler.idCount();
        for (uint256 i = 0; i < n; i++) {
            uint64 id = handler.ids(i);
            assertLe(vesting.released(id), vesting.allocation(id), "OVER-RELEASE: released > allocation");
        }
    }
}
