// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ILxLyBridge} from "../src/etc/ILxLyBridge.sol";
import {MigrationManager} from "../src/MigrationManager.sol";

/// @notice Minimal ERC20 (the verified-source bundle ships no plain ERC20).
abstract contract MinimalERC20 is IERC20 {
    string public name;
    string public symbol;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
    }

    function decimals() public pure virtual returns (uint8) {
        return 18;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        _spendAllowance(from, msg.sender, amount);
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount, "insufficient balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    function _mint(address to, uint256 amount) internal {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(balanceOf[from] >= amount, "insufficient balance");
        balanceOf[from] -= amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    function _spendAllowance(address owner, address spender, uint256 amount) internal {
        uint256 current = allowance[owner][spender];
        if (current != type(uint256).max) {
            require(current >= amount, "insufficient allowance");
            allowance[owner][spender] = current - amount;
        }
    }
}

/// @notice 6-decimal mintable ERC20 standing in for USDC.
contract MockERC20 is MinimalERC20 {
    constructor() MinimalERC20("Mock USDC", "mUSDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Minimal ERC-1967 proxy (implementation slot + init delegatecall),
/// standing in for the production TransparentUpgradeableProxy in tests.
contract MinimalProxy {
    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    constructor(address impl, bytes memory data) {
        assembly {
            sstore(IMPL_SLOT, impl)
        }
        if (data.length > 0) {
            (bool ok, bytes memory ret) = impl.delegatecall(data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    fallback() external payable {
        address impl;
        assembly {
            impl := sload(IMPL_SLOT)
        }
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    receive() external payable {}
}

/// @notice LxLy bridge stand-in: network 0, no-op asset/message functions, plus a
/// helper that delivers a COMPLETE_MIGRATION message the way the real bridge would.
contract MockBridge is ILxLyBridge {
    function networkID() external pure returns (uint32) {
        return 0;
    }

    function gasTokenAddress() external pure returns (address) {
        return address(0);
    }

    function gasTokenNetwork() external pure returns (uint32) {
        return 0;
    }

    function bridgeAsset(uint32, address, uint256, address, bool, bytes calldata) external payable {}

    function claimAsset(
        bytes32[32] calldata,
        bytes32[32] calldata,
        uint256,
        bytes32,
        bytes32,
        uint32,
        address,
        uint32,
        address,
        uint256,
        bytes calldata
    ) external {}

    function claimMessage(
        bytes32[32] calldata,
        bytes32[32] calldata,
        uint256,
        bytes32,
        bytes32,
        uint32,
        address,
        uint32,
        address,
        uint256,
        bytes calldata
    ) external {}

    function bridgeMessage(uint32, address, bool, bytes calldata) external payable {}

    function wrappedAddressIsNotMintable(address) external pure returns (bool) {
        return false;
    }

    /// @notice Deliver a COMPLETE_MIGRATION cross-network message to the MigrationManager.
    function deliverCompleteMigration(
        MigrationManager mm,
        address nativeConverter,
        uint32 originNetwork,
        uint256 shares,
        uint256 assets
    ) external {
        bytes memory data = abi.encode(
            MigrationManager.CrossNetworkInstruction.COMPLETE_MIGRATION, abi.encode(shares, assets)
        );
        mm.onMessageReceived(nativeConverter, originNetwork, data);
    }
}

/// @notice Escrow holding cash lent out by LiquidityCappedVault. Approves the vault
/// so withdrawals can pull repayable liquidity back.
contract MarketEscrow {
    IERC20 public immutable asset;

    constructor(IERC20 asset_, address vault) {
        asset = asset_;
        asset_.approve(vault, type(uint256).max);
    }

    /// @notice Destroy escrow cash (models borrower default / market loss).
    function burnCash(uint256 amount) external {
        asset.transfer(address(0xdEaD), amount);
    }
}

/// @notice MetaMorpho-shaped ERC-4626 vault: deposits sit as idle cash or are lent
/// into a market. `totalAssets` is face value (idle + lent face incl. accrued
/// interest). Withdrawals are capped by available liquidity (idle + repayable
/// market liquidity), exactly like MetaMorpho's liquidity-capped maxWithdraw.
/// Full utilization (all cash lent, no repayable liquidity) drives
/// maxWithdraw to 0 while face value stays positive, and previewWithdraw(0)
/// still returns 0.
contract LiquidityCappedVault is MinimalERC20 {
    IERC20 public immutable assetToken;
    MarketEscrow public immutable market;

    /// @notice Face value of loans outstanding (principal + accrued interest).
    uint256 public marketFace;
    /// @notice Portion of marketFace withdrawable on demand (repayable liquidity).
    uint256 public marketLiquidity;
    /// @notice Losses not yet realized in face value (unrealized bad debt).
    uint256 public unrealizedBadDebt;

    constructor(IERC20 asset_) MinimalERC20("Liquidity Capped Vault", "LCV") {
        assetToken = asset_;
        market = new MarketEscrow(asset_, address(this));
    }

    // ----- views -----

    function asset() external view returns (address) {
        return address(assetToken);
    }

    function idleCash() public view returns (uint256) {
        return assetToken.balanceOf(address(this));
    }

    function totalAssets() public view returns (uint256) {
        return idleCash() + marketFace;
    }

    function recoverableAssets() public view returns (uint256) {
        return totalAssets() - unrealizedBadDebt;
    }

    function availableLiquidity() public view returns (uint256) {
        return idleCash() + marketLiquidity;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = totalSupply;
        if (supply == 0) return assets;
        return Math.mulDiv(assets, supply, totalAssets());
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = totalSupply;
        if (supply == 0) return shares;
        return Math.mulDiv(shares, totalAssets(), supply);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxMint(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        return Math.min(convertToAssets(balanceOf[owner]), availableLiquidity());
    }

    function maxRedeem(address owner) external view returns (uint256) {
        return Math.min(balanceOf[owner], convertToShares(availableLiquidity()));
    }

    function previewDeposit(uint256 assets) external view returns (uint256) {
        return convertToShares(assets);
    }

    function previewMint(uint256 shares) external view returns (uint256) {
        uint256 supply = totalSupply;
        if (supply == 0) return shares;
        return Math.mulDiv(shares, totalAssets(), supply, Math.Rounding.Ceil);
    }

    function previewWithdraw(uint256 assets) external view returns (uint256) {
        uint256 supply = totalSupply;
        if (supply == 0) return assets;
        return Math.mulDiv(assets, supply, totalAssets(), Math.Rounding.Ceil);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return convertToAssets(shares);
    }

    // ----- entry points -----

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        assetToken.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function mint(uint256 shares, address receiver) external returns (uint256 assets) {
        assets = this.previewMint(shares);
        assetToken.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        require(assets <= availableLiquidity(), "insufficient liquidity");
        shares = this.previewWithdraw(assets);
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        _payOut(receiver, assets);
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        assets = convertToAssets(shares);
        require(assets <= availableLiquidity(), "insufficient liquidity");
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        _payOut(receiver, assets);
    }

    function _payOut(address receiver, uint256 assets) internal {
        uint256 idle = idleCash();
        if (idle < assets) {
            uint256 pulled = assets - idle;
            assetToken.transferFrom(address(market), address(this), pulled);
            marketFace -= pulled;
            marketLiquidity -= pulled;
        }
        assetToken.transfer(receiver, assets);
    }

    // ----- market simulation -----

    /// @notice Lend idle cash into the market (borrower draws).
    function lend(uint256 amount) external {
        require(amount <= idleCash(), "lend exceeds idle");
        assetToken.transfer(address(market), amount);
        marketFace += amount;
    }

    /// @notice Borrowers repay: cash returns to idle.
    function repay(uint256 amount) external {
        require(amount <= marketFace, "repay exceeds face");
        assetToken.transferFrom(address(market), address(this), amount);
        marketFace -= amount;
        if (marketLiquidity > marketFace) marketLiquidity = marketFace;
    }

    /// @notice Set how much of the market face is withdrawable on demand.
    function setMarketLiquidity(uint256 x) external {
        require(x <= marketFace, "liquidity exceeds face");
        marketLiquidity = x;
    }

    /// @notice Accrue interest on outstanding loans (face grows, cash unchanged).
    function accrueInterest(uint256 amount) external {
        marketFace += amount;
    }

    /// @notice Mark losses that are real but not yet realized in face value.
    function setUnrealizedBadDebt(uint256 x) external {
        require(x <= marketFace, "bad debt exceeds face");
        unrealizedBadDebt = x;
    }

    /// @notice Realize marked losses: face and escrow cash fall.
    function realizeLoss() external {
        uint256 loss = unrealizedBadDebt;
        unrealizedBadDebt = 0;
        marketFace -= loss;
        uint256 escrowBal = assetToken.balanceOf(address(market));
        market.burnCash(Math.min(loss, escrowBal));
        uint256 cap = Math.min(marketFace, assetToken.balanceOf(address(market)));
        if (marketLiquidity > cap) marketLiquidity = cap;
    }

    /// @notice Write down market value while the market stays liquid (P3-1 impairment).
    function writeDown(uint256 loss) external {
        require(loss <= marketFace, "loss exceeds face");
        marketFace -= loss;
        market.burnCash(loss);
        if (marketLiquidity > marketFace) marketLiquidity = marketFace;
    }
}

/// @notice ERC-4626-shaped vault that accepts deposits but reports zero liquidity
/// forever: maxWithdraw/maxRedeem are 0, withdraw/redeem revert, while
/// previewWithdraw(0) returns 0. Used by the original T13 cell (admin vault swap).
contract IlliquidVault is MinimalERC20 {
    IERC20 public immutable assetToken;

    constructor(IERC20 asset_) MinimalERC20("Illiquid Vault", "ILLQ") {
        assetToken = asset_;
    }

    function asset() external view returns (address) {
        return address(assetToken);
    }

    function totalAssets() public view returns (uint256) {
        return assetToken.balanceOf(address(this));
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = totalSupply;
        if (supply == 0) return assets;
        return Math.mulDiv(assets, supply, totalAssets());
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = totalSupply;
        if (supply == 0) return shares;
        return Math.mulDiv(shares, totalAssets(), supply);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxMint(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function maxWithdraw(address) external pure returns (uint256) {
        return 0;
    }

    function maxRedeem(address) external pure returns (uint256) {
        return 0;
    }

    function previewDeposit(uint256 assets) external view returns (uint256) {
        return convertToShares(assets);
    }

    function previewMint(uint256 shares) external view returns (uint256) {
        uint256 supply = totalSupply;
        if (supply == 0) return shares;
        return Math.mulDiv(shares, totalAssets(), supply, Math.Rounding.Ceil);
    }

    function previewWithdraw(uint256 assets) external view returns (uint256) {
        return convertToShares(assets);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return convertToAssets(shares);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = convertToShares(assets);
        assetToken.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function mint(uint256 shares, address receiver) external returns (uint256 assets) {
        assets = this.previewMint(shares);
        assetToken.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256, address, address) external pure returns (uint256) {
        revert("illiquid");
    }

    function redeem(uint256, address, address) external pure returns (uint256) {
        revert("illiquid");
    }
}
