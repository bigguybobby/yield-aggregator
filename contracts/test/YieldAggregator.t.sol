// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/YieldAggregator.sol";

contract MockAsset {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) {
        require(balanceOf[msg.sender] >= a); balanceOf[msg.sender] -= a; balanceOf[to] += a; return true;
    }
    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        require(balanceOf[f] >= a && allowance[f][msg.sender] >= a);
        allowance[f][msg.sender] -= a; balanceOf[f] -= a; balanceOf[t] += a; return true;
    }
}

contract MockStrategy {
    MockAsset public asset;
    uint256 public totalDeposited;
    uint256 public yieldAmount;

    constructor(address _asset) { asset = MockAsset(_asset); }

    function deposit(uint256 a) external { totalDeposited += a; }
    function withdraw(uint256 a) external {
        totalDeposited -= a;
        asset.transfer(msg.sender, a);
    }
    function harvest() external returns (uint256) {
        uint256 y = yieldAmount;
        yieldAmount = 0;
        if (y > 0) asset.transfer(msg.sender, y);
        return y;
    }
    function estimatedAPR() external pure returns (uint256) { return 1000; }
    function simulateYield(uint256 a) external { asset.mint(address(this), a); yieldAmount = a; }
}

contract YieldAggregatorTest is Test {
    YieldAggregator vault;
    MockAsset asset;
    MockStrategy strategy;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        asset = new MockAsset();
        vault = new YieldAggregator(address(asset), "YieldVault", "yVLT", 1000); // 10% perf fee
        strategy = new MockStrategy(address(asset));
        vault.addStrategy(address(strategy));
        vault.setActiveStrategy(address(strategy));

        asset.mint(alice, 1000e18);
        asset.mint(bob, 1000e18);
        vm.prank(alice); asset.approve(address(vault), type(uint256).max);
        vm.prank(bob); asset.approve(address(vault), type(uint256).max);
    }

    // ─── Constructor ─────────────────────────────────────────────────
    function test_constructor() public view {
        assertEq(vault.name(), "YieldVault");
        assertEq(vault.symbol(), "yVLT");
        assertEq(vault.performanceFeeBps(), 1000);
    }

    function test_constructor_zeroAsset() public {
        vm.expectRevert(bytes("zero asset"));
        new YieldAggregator(address(0), "x", "x", 0);
    }

    function test_constructor_feeTooHigh() public {
        vm.expectRevert(bytes("fee too high"));
        new YieldAggregator(address(asset), "x", "x", 2001);
    }

    // ─── Deposit ─────────────────────────────────────────────────────
    function test_deposit() public {
        vm.prank(alice);
        uint256 shares = vault.deposit(100e18);
        assertEq(shares, 100e18);
        assertEq(vault.balanceOf(alice), 100e18);
        assertEq(vault.totalAssets(), 100e18);
    }

    function test_deposit_zero() public {
        vm.prank(alice);
        vm.expectRevert(bytes("zero amount"));
        vault.deposit(0);
    }

    function test_deposit_paused() public {
        vault.setPaused(true);
        vm.prank(alice);
        vm.expectRevert(bytes("paused"));
        vault.deposit(100e18);
    }

    function test_deposit_multiple() public {
        vm.prank(alice);
        vault.deposit(100e18);
        vm.prank(bob);
        uint256 shares = vault.deposit(100e18);
        assertEq(shares, 100e18); // 1:1 since no yield yet
    }

    // ─── Withdraw ────────────────────────────────────────────────────
    function test_withdraw() public {
        vm.prank(alice);
        vault.deposit(100e18);
        vm.prank(alice);
        vault.withdraw(50e18);
        assertEq(vault.balanceOf(alice), 50e18);
        assertEq(asset.balanceOf(alice), 950e18);
    }

    function test_withdraw_zero() public {
        vm.prank(alice);
        vm.expectRevert(bytes("zero shares"));
        vault.withdraw(0);
    }

    function test_withdraw_insufficient() public {
        vm.prank(alice);
        vm.expectRevert(bytes("insufficient"));
        vault.withdraw(1);
    }

    // ─── Harvest ─────────────────────────────────────────────────────
    function test_harvest() public {
        vm.prank(alice);
        vault.deposit(100e18);
        strategy.simulateYield(10e18); // 10% yield
        vault.harvest();
        // 10% fee = 1e18, net yield = 9e18
        assertEq(vault.totalAssets(), 109e18);
        assertEq(vault.accumulatedFees(), 1e18);
    }

    function test_harvest_noStrategy() public {
        vault.setActiveStrategy(address(0));
        vm.expectRevert(bytes("no strategy"));
        vault.harvest();
    }

    // ─── Collect Fees ────────────────────────────────────────────────
    function test_collectFees() public {
        vm.prank(alice);
        vault.deposit(100e18);
        strategy.simulateYield(10e18);
        vault.harvest();
        uint256 ownerBal = asset.balanceOf(address(this));
        vault.collectFees();
        assertEq(asset.balanceOf(address(this)), ownerBal + 1e18);
        assertEq(vault.accumulatedFees(), 0);
    }

    function test_collectFees_noFees() public {
        vm.expectRevert(bytes("no fees"));
        vault.collectFees();
    }

    // ─── Strategy Management ─────────────────────────────────────────
    function test_addStrategy() public view {
        assertTrue(vault.isStrategy(address(strategy)));
        assertEq(vault.strategyCount(), 1);
    }

    function test_addStrategy_zero() public {
        vm.expectRevert(bytes("zero strategy"));
        vault.addStrategy(address(0));
    }

    function test_addStrategy_already() public {
        vm.expectRevert(bytes("already added"));
        vault.addStrategy(address(strategy));
    }

    function test_setActiveStrategy_unknown() public {
        vm.expectRevert(bytes("unknown strategy"));
        vault.setActiveStrategy(makeAddr("random"));
    }

    function test_setActiveStrategy_zero() public {
        vault.setActiveStrategy(address(0)); // allowed = disable
        assertEq(vault.activeStrategy(), address(0));
    }

    // ─── Views ───────────────────────────────────────────────────────
    function test_pricePerShare_initial() public view {
        assertEq(vault.pricePerShare(), 1e18);
    }

    function test_pricePerShare_afterYield() public {
        vm.prank(alice);
        vault.deposit(100e18);
        strategy.simulateYield(10e18);
        vault.harvest();
        // totalAssets = 109, totalSupply = 100
        assertEq(vault.pricePerShare(), 109e16); // 1.09e18
    }

    function test_previewDeposit() public {
        vm.prank(alice);
        vault.deposit(100e18);
        assertEq(vault.previewDeposit(50e18), 50e18);
    }

    function test_previewWithdraw() public {
        vm.prank(alice);
        vault.deposit(100e18);
        assertEq(vault.previewWithdraw(50e18), 50e18);
    }

    function test_previewWithdraw_empty() public view {
        assertEq(vault.previewWithdraw(50e18), 0);
    }
}
