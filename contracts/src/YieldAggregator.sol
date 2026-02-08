// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title YieldAggregator — Auto-compounding vault with pluggable strategies
interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IStrategy {
    function deposit(uint256 amount) external;
    function withdraw(uint256 amount) external;
    function harvest() external returns (uint256);
    function totalDeposited() external view returns (uint256);
    function estimatedAPR() external view returns (uint256);
}

contract YieldAggregator {
    IERC20 public immutable asset;
    address public owner;

    // Shares
    string public name;
    string public symbol;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;

    // Strategies
    address[] public strategies;
    mapping(address => bool) public isStrategy;
    address public activeStrategy;

    uint256 public totalAssets;
    uint256 public performanceFeeBps; // max 2000 = 20%
    uint256 public accumulatedFees;
    bool public paused;

    event Deposited(address indexed user, uint256 assets, uint256 shares);
    event Withdrawn(address indexed user, uint256 assets, uint256 shares);
    event Harvested(uint256 yield, uint256 fee);
    event StrategyAdded(address indexed strategy);
    event StrategyChanged(address indexed from, address indexed to);

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }
    modifier whenNotPaused() { require(!paused, "paused"); _; }

    constructor(address _asset, string memory _name, string memory _symbol, uint256 _feeBps) {
        require(_asset != address(0), "zero asset");
        require(_feeBps <= 2000, "fee too high");
        asset = IERC20(_asset);
        name = _name;
        symbol = _symbol;
        owner = msg.sender;
        performanceFeeBps = _feeBps;
    }

    function deposit(uint256 _amount) external whenNotPaused returns (uint256 shares) {
        require(_amount > 0, "zero amount");
        shares = totalSupply == 0 ? _amount : (_amount * totalSupply) / totalAssets;
        require(shares > 0, "zero shares");

        require(asset.transferFrom(msg.sender, address(this), _amount), "transfer failed");
        totalAssets += _amount;
        totalSupply += shares;
        balanceOf[msg.sender] += shares;

        // Deploy to active strategy if set
        if (activeStrategy != address(0)) {
            asset.transfer(activeStrategy, _amount);
            IStrategy(activeStrategy).deposit(_amount);
        }

        emit Deposited(msg.sender, _amount, shares);
    }

    function withdraw(uint256 _shares) external returns (uint256 assets) {
        require(_shares > 0, "zero shares");
        require(balanceOf[msg.sender] >= _shares, "insufficient");

        assets = (_shares * totalAssets) / totalSupply;
        require(assets > 0, "zero assets");

        balanceOf[msg.sender] -= _shares;
        totalSupply -= _shares;
        totalAssets -= assets;

        // Pull from strategy if needed
        uint256 available = asset.balanceOf(address(this));
        if (available < assets && activeStrategy != address(0)) {
            IStrategy(activeStrategy).withdraw(assets - available);
        }

        require(asset.transfer(msg.sender, assets), "transfer failed");
        emit Withdrawn(msg.sender, assets, _shares);
    }

    function harvest() external onlyOwner {
        require(activeStrategy != address(0), "no strategy");
        uint256 yield_ = IStrategy(activeStrategy).harvest();
        if (yield_ == 0) return;

        uint256 fee = (yield_ * performanceFeeBps) / 10000;
        accumulatedFees += fee;
        totalAssets += yield_ - fee;

        emit Harvested(yield_, fee);
    }

    function collectFees() external onlyOwner {
        uint256 fees = accumulatedFees;
        require(fees > 0, "no fees");
        accumulatedFees = 0;

        uint256 available = asset.balanceOf(address(this));
        if (available < fees && activeStrategy != address(0)) {
            IStrategy(activeStrategy).withdraw(fees - available);
        }
        require(asset.transfer(owner, fees), "transfer failed");
    }

    // ─── Strategy Management ─────────────────────────────────────────
    function addStrategy(address _strategy) external onlyOwner {
        require(_strategy != address(0), "zero strategy");
        require(!isStrategy[_strategy], "already added");
        isStrategy[_strategy] = true;
        strategies.push(_strategy);
        emit StrategyAdded(_strategy);
    }

    function setActiveStrategy(address _strategy) external onlyOwner {
        require(isStrategy[_strategy] || _strategy == address(0), "unknown strategy");
        address old = activeStrategy;
        activeStrategy = _strategy;
        emit StrategyChanged(old, _strategy);
    }

    function setPaused(bool _p) external onlyOwner { paused = _p; }

    // ─── Views ───────────────────────────────────────────────────────
    function pricePerShare() external view returns (uint256) {
        if (totalSupply == 0) return 1e18;
        return (totalAssets * 1e18) / totalSupply;
    }

    function previewDeposit(uint256 _amount) external view returns (uint256) {
        if (totalSupply == 0) return _amount;
        return (_amount * totalSupply) / totalAssets;
    }

    function previewWithdraw(uint256 _shares) external view returns (uint256) {
        if (totalSupply == 0) return 0;
        return (_shares * totalAssets) / totalSupply;
    }

    function strategyCount() external view returns (uint256) { return strategies.length; }
}
