// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "./IERC20.sol";
import {IERC20 as IERC20Compat} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RewardsVault4626} from "./RewardsVault4626.sol";
import {FixedPointMathLib} from "../math/FixedPointMathLib.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IUniswapV2Router02} from "../uniswap/v2-periphery/interfaces/IUniswapV2Router02.sol";
import {IRewardsVaultAutoCompounder} from "./interfaces/IRewardsVaultAutoCompounder.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";

/// @title RewardsVaultAutoCompounder
/// @notice Simplified auto-compounder for RewardsVault4626
/// @dev This contract allows users to deposit and automatically claims rewards to reinvest them
contract RewardsVaultAutoCompounder is IERC20, ReentrancyGuard, IRewardsVaultAutoCompounder, ERC165 {
    using FixedPointMathLib for uint256;
    using SafeERC20 for IERC20Compat;

    /*///////////////////////////////////////////////////////////////
                            STORAGE VARIABLES
    //////////////////////////////////////////////////////////////*/

    /// @dev Scaling factor of the reward-per-share accumulators
    uint256 private constant REWARD_PRECISION = 1e27;

    /// @notice The underlying vault
    RewardsVault4626 public immutable VAULT;

    /// @notice The underlying asset token
    IERC20 public immutable ASSET;

    /// @notice Uniswap V2 router for swaps
    IUniswapV2Router02 public immutable UNISWAP_ROUTER;

    /// @notice Intermediate token for swaps (e.g., WETH, USDC)
    address public immutable INTERMEDIATE_TOKEN;

    /// @notice Name of the autocompounder token
    string public name;

    /// @notice Symbol of the autocompounder token
    string public symbol;

    /// @notice Number of decimals
    uint8 public immutable DECIMALS;

    /// @notice Total supply of autocompounder tokens
    uint256 public totalSupply;

    /// @notice Contract owner
    address public owner;

    /// @notice Pending owner from a two-step transferOwnership flow.
    address public pendingOwner;

    /// @notice Minimum threshold to perform automatic claim
    uint256 public minimumClaimThreshold;

    /// @notice Maximum allowed slippage for swaps (in basis points, e.g., 300 = 3%)
    uint256 public maxSlippage;

    /*///////////////////////////////////////////////////////////////
                                STRUCTS
    //////////////////////////////////////////////////////////////*/

    struct UserInfo {
        uint256 depositTimestamp; // Timestamp of first deposit
        uint256 totalDeposited; // Total deposited by user
    }

    /*///////////////////////////////////////////////////////////////
                                MAPPINGS
    //////////////////////////////////////////////////////////////*/

    /// @notice User balances in the autocompounder
    mapping(address => uint256) public override balanceOf;

    /// @notice Allowances for transfers
    mapping(address => mapping(address => uint256)) public override allowance;

    /// @notice User information
    mapping(address => UserInfo) public userInfo;

    /// @notice Custom swap paths for each reward token to asset
    mapping(address => address[]) public swapPaths;

    /// @notice Reward tokens held here that are owed to specific users and must not be compounded
    mapping(address => uint256) public reservedRewards;

    /// @dev Reward tokens that have been allocated to users at least once
    address[] private _allocatedTokens;

    /// @dev Cumulative rewards allocated per autocompounder share (token => amount)
    mapping(address => uint256) private _rewardPerShare;

    /// @dev Accumulator value at the user's last settlement (user => token => amount)
    mapping(address => mapping(address => uint256)) private _rewardPerSharePaid;

    /// @dev Settled rewards not paid out yet (user => token => amount)
    mapping(address => mapping(address => uint256)) private _pendingRewards;

    /*///////////////////////////////////////////////////////////////
                                MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /*///////////////////////////////////////////////////////////////
                               CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(
        RewardsVault4626 _vault,
        string memory _name,
        string memory _symbol,
        uint256 _minimumClaimThreshold,
        IUniswapV2Router02 _uniswapRouter,
        address _intermediateToken,
        uint256 _maxSlippage
    ) {
        VAULT = _vault;
        ASSET = IERC20(_vault.asset());
        name = _name;
        symbol = _symbol;
        DECIMALS = _vault.decimals();
        owner = msg.sender;
        minimumClaimThreshold = _minimumClaimThreshold;
        UNISWAP_ROUTER = _uniswapRouter;
        INTERMEDIATE_TOKEN = _intermediateToken;

        if (_maxSlippage > 5000) revert InvalidSlippage(); // Max 50%
        maxSlippage = _maxSlippage;

        // Set up default path for asset (no swap needed)
        address[] memory directPath = new address[](1);
        directPath[0] = address(ASSET);
        swapPaths[address(ASSET)] = directPath;
    }

    /*///////////////////////////////////////////////////////////////
                        DEPOSIT/WITHDRAWAL LOGIC
    //////////////////////////////////////////////////////////////*/

    /// @notice Deposits assets into the autocompounder
    /// @param assets Amount of assets to deposit
    /// @param receiver Address that will receive autocompounder shares
    /// @return shares Number of shares minted
    function deposit(uint256 assets, address receiver) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert InvalidAmount();
        if (receiver == address(0)) revert InvalidReceiver();

        // Compound rewards already earned by the current holders before a new share price is taken
        if (totalSupply > 0) _autoCompound();

        // Calculate shares to mint
        shares = _convertToShares(assets);
        if (shares == 0) revert InvalidAmount();

        // Transfer assets from user to this contract
        if (!ASSET.transferFrom(msg.sender, address(this), assets)) revert TransferFailed();

        // Approve and deposit into vault
        IERC20Compat(address(ASSET)).forceApprove(address(VAULT), assets);
        VAULT.deposit(assets, address(this));

        // Mint autocompounder shares
        _mint(receiver, shares);

        // Update user info
        if (userInfo[receiver].depositTimestamp == 0) {
            userInfo[receiver].depositTimestamp = block.timestamp;
        }
        userInfo[receiver].totalDeposited += assets;

        emit Deposit(receiver, assets, shares);
    }

    /// @notice Withdraws assets from the autocompounder
    /// @param shares Number of shares to burn
    /// @param receiver Address that will receive the assets
    /// @return assets Amount of assets received
    function withdraw(uint256 shares, address receiver) external nonReentrant returns (uint256 assets) {
        if (shares == 0) revert InvalidAmount();
        if (receiver == address(0)) revert InvalidReceiver();

        assets = _redeemShares(msg.sender, shares, receiver);
    }

    /// @notice Mints exact autocompounder shares
    /// @param shares Exact number of shares to mint
    /// @param receiver Address that will receive shares
    /// @return assets Amount of assets required
    function mint(uint256 shares, address receiver) external nonReentrant returns (uint256 assets) {
        if (shares == 0) revert InvalidAmount();
        if (receiver == address(0)) revert InvalidReceiver();

        // Compound rewards already earned by the current holders before a new share price is taken
        if (totalSupply > 0) _autoCompound();

        // Calculate required assets, rounded up in favor of the existing holders
        assets = totalSupply == 0 ? shares : shares.mulDivUp(totalAssets(), totalSupply);

        // Transfer assets from user to this contract
        if (!ASSET.transferFrom(msg.sender, address(this), assets)) revert TransferFailed();

        // Approve and deposit into vault
        IERC20Compat(address(ASSET)).forceApprove(address(VAULT), assets);
        VAULT.deposit(assets, address(this));

        // Mint autocompounder shares
        _mint(receiver, shares);

        // Update user info
        if (userInfo[receiver].depositTimestamp == 0) {
            userInfo[receiver].depositTimestamp = block.timestamp;
        }
        userInfo[receiver].totalDeposited += assets;

        emit Deposit(receiver, assets, shares);
    }

    /// @notice Redeems exact autocompounder shares
    /// @param shares Exact number of shares to burn
    /// @param receiver Address that will receive assets
    /// @param owner_ Owner of shares (for allowance)
    /// @return assets Amount of assets received
    function redeem(uint256 shares, address receiver, address owner_) external nonReentrant returns (uint256 assets) {
        if (shares == 0) revert InvalidAmount();
        if (receiver == address(0)) revert InvalidReceiver();

        // Check allowances if not the owner
        if (msg.sender != owner_) {
            uint256 allowed = allowance[owner_][msg.sender];
            if (allowed != type(uint256).max) {
                allowance[owner_][msg.sender] = allowed - shares;
            }
        }

        assets = _redeemShares(owner_, shares, receiver);
    }

    /// @dev Burns `shares` of `owner_` and sends the underlying assets to `receiver`
    function _redeemShares(address owner_, uint256 shares, address receiver) internal returns (uint256 assets) {
        if (shares > balanceOf[owner_]) revert InsufficientBalance();

        // Calculate vault shares BEFORE burning autocompounder shares
        uint256 vaultSharesToRedeem = _convertToVaultShares(shares);
        if (vaultSharesToRedeem == 0) revert InvalidAmount();

        _reduceTotalDeposited(owner_, shares);

        // Burn autocompounder shares
        _burn(owner_, shares);

        // Withdraw from vault and transfer to receiver
        assets = VAULT.redeem(vaultSharesToRedeem, receiver, address(this));

        emit Withdraw(owner_, shares, assets);
    }

    /*///////////////////////////////////////////////////////////////
                           AUTO-COMPOUND LOGIC
    //////////////////////////////////////////////////////////////*/

    /// @notice Performs auto-compounding by claiming all rewards and swapping them to asset
    /// @dev This function claims rewards, swaps them via Uniswap, then reinvests in the vault
    ///      Rewards reserved for individual users by claimUserRewards are left untouched.
    function autoCompound() external nonReentrant {
        _autoCompound();
    }

    function _autoCompound() internal {
        // Claim all available rewards for this contract
        VAULT.claimAllRewards();

        uint256 totalAssetsToReinvest = 0;
        uint256 swapCount = 0;

        // Get the list of reward tokens from the vault
        uint256 rewardTokensLength = VAULT.getRewardTokensLength();

        for (uint256 i = 0; i < rewardTokensLength; i++) {
            address rewardToken = VAULT.rewardTokens(i);
            uint256 rewardBalance = _unallocatedRewards(rewardToken);

            if (rewardBalance > 0 && rewardBalance >= minimumClaimThreshold) {
                uint256 assetsObtained;

                // If reward token is already the vault's asset, no swap needed
                if (rewardToken == address(ASSET)) {
                    assetsObtained = rewardBalance;
                } else {
                    // Swap reward token to vault asset
                    assetsObtained = _swapRewardToAsset(rewardToken, rewardBalance);
                    if (assetsObtained > 0) {
                        swapCount++;
                    }
                }

                totalAssetsToReinvest += assetsObtained;
            }
        }

        // Reinvest all obtained assets in the vault
        if (totalAssetsToReinvest > 0) {
            IERC20Compat(address(ASSET)).forceApprove(address(VAULT), totalAssetsToReinvest);
            VAULT.deposit(totalAssetsToReinvest, address(this));
        }

        emit AutoCompound(totalAssetsToReinvest, swapCount);
    }

    /// @notice Allows users to claim their rewards proportionally
    /// @dev Everything harvested so far is allocated to all holders pro rata. The caller is paid
    ///      right away; the shares of the other holders are reserved for them, so claiming twice
    ///      pays nothing and autoCompound cannot hand a claimer a second cut.
    function claimUserRewards() external nonReentrant {
        VAULT.claimAllRewards();

        // Allocate all harvested reward tokens proportionally
        uint256 rewardTokensLength = VAULT.getRewardTokensLength();
        for (uint256 i = 0; i < rewardTokensLength; i++) {
            _allocateRewards(VAULT.rewardTokens(i));
        }

        _settleRewards(msg.sender);

        bool claimed;
        uint256 length = _allocatedTokens.length;
        for (uint256 i = 0; i < length; i++) {
            address rewardToken = _allocatedTokens[i];
            uint256 userReward = _pendingRewards[msg.sender][rewardToken];
            if (userReward == 0) continue;

            claimed = true;
            _pendingRewards[msg.sender][rewardToken] = 0;
            reservedRewards[rewardToken] -= userReward;
            if (!IERC20(rewardToken).transfer(msg.sender, userReward)) revert TransferFailed();
            emit RewardsClaimed(msg.sender, rewardToken, userReward);
        }

        if (!claimed && balanceOf[msg.sender] == 0) revert InvalidAmount();
    }

    /// @notice Compounds the rewards reserved for `user` into additional shares for that user
    /// @dev Lets holders that never claim (e.g. a Slice) still have their reserved rewards
    ///      reinvested. Restricted to the user and the owner because the swap has slippage.
    /// @return shares Number of autocompounder shares minted to the user
    function compoundUserRewards(address user) external nonReentrant returns (uint256 shares) {
        if (msg.sender != user && msg.sender != owner) revert NotOwner();

        // Same as in deposit: the new shares must not take part in rewards earned before
        if (totalSupply > 0) _autoCompound();
        _settleRewards(user);

        uint256 assets;
        uint256 length = _allocatedTokens.length;
        for (uint256 i = 0; i < length; i++) {
            address rewardToken = _allocatedTokens[i];
            uint256 userReward = _pendingRewards[user][rewardToken];
            if (userReward == 0) continue;

            uint256 assetsObtained = _swapRewardToAsset(rewardToken, userReward);
            if (assetsObtained == 0) continue; // Stays claimable

            _pendingRewards[user][rewardToken] = 0;
            reservedRewards[rewardToken] -= userReward;
            assets += assetsObtained;
        }

        shares = _convertToShares(assets);
        if (shares == 0) revert InvalidAmount();

        IERC20Compat(address(ASSET)).forceApprove(address(VAULT), assets);
        VAULT.deposit(assets, address(this));

        _mint(user, shares);
        userInfo[user].totalDeposited += assets;

        emit Deposit(user, assets, shares);
    }

    /*///////////////////////////////////////////////////////////////
                            VIEW FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns the total amount of managed assets
    function totalAssets() public view returns (uint256) {
        return VAULT.assetsOf(address(this));
    }

    /// @notice Returns user's assets
    function assetsOf(address user) public view returns (uint256) {
        return _convertToAssets(balanceOf[user]);
    }

    /// @notice Returns current exchange rate (autocompounder shares / assets)
    function exchangeRate() public view returns (uint256) {
        if (totalSupply == 0) return 1e18;
        return totalAssets().mulDivDown(1e18, totalSupply);
    }

    /// @notice Returns user information
    function getUserInfo(address user) external view returns (uint256 depositTimestamp, uint256 totalDeposited) {
        UserInfo memory info = userInfo[user];
        return (info.depositTimestamp, info.totalDeposited);
    }

    /// @notice Returns if a user can withdraw. The AutoCompounder is the
    ///         actual vault depositor, so the relevant lock is on this
    ///         contract's vault position, not on the user themselves.
    function canWithdraw(address /* user */) external view returns (bool) {
        return VAULT.isUnlocked(address(this));
    }

    /// @notice Get user's proportional rewards for all reward tokens
    /// @param user Address of the user
    /// @return tokens Array of reward token addresses
    /// @return amounts Array of claimable reward amounts corresponding to each token (user's proportional share)
    function getUserReward(address user) external view returns (address[] memory tokens, uint256[] memory amounts) {
        uint256 userShares = balanceOf[user];

        // Get rewards from the underlying vault for this autocompounder contract
        (address[] memory vaultTokens, uint256[] memory vaultAmounts) = VAULT.getUserReward(address(this));

        uint256 length = vaultTokens.length;
        uint256 total;
        amounts = new uint256[](length);

        for (uint256 i = 0; i < length; i++) {
            // Rewards already allocated to the user...
            amounts[i] = _earned(user, vaultTokens[i]);

            // ...plus the proportional share of what has not been allocated yet
            if (userShares > 0) {
                uint256 unallocated = vaultAmounts[i] + _unallocatedRewards(vaultTokens[i]);
                amounts[i] += unallocated.mulDivDown(userShares, totalSupply);
            }
            total += amounts[i];
        }

        // If user has no shares and nothing left to claim, return empty arrays
        if (userShares == 0 && total == 0) return (new address[](0), new uint256[](0));
        tokens = vaultTokens;
    }

    /*///////////////////////////////////////////////////////////////
                           INTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    function _convertToShares(uint256 assets) internal view returns (uint256) {
        if (totalSupply == 0) return assets;
        return assets.mulDivDown(totalSupply, totalAssets());
    }

    function _convertToAssets(uint256 shares) internal view returns (uint256) {
        if (totalSupply == 0) return shares;
        return shares.mulDivDown(totalAssets(), totalSupply);
    }

    function _convertToVaultShares(uint256 autocompounderShares) internal view returns (uint256) {
        if (totalSupply == 0) return 0;
        uint256 vaultBalance = VAULT.balanceOf(address(this));
        return autocompounderShares.mulDivDown(vaultBalance, totalSupply);
    }

    /// @dev Reward tokens held by this contract that are not reserved for a specific user
    function _unallocatedRewards(address rewardToken) internal view returns (uint256) {
        return IERC20(rewardToken).balanceOf(address(this)) - reservedRewards[rewardToken];
    }

    /// @dev Allocates all unreserved rewards of a token to the current holders
    function _allocateRewards(address rewardToken) internal {
        if (totalSupply == 0) return;

        uint256 perShare = _unallocatedRewards(rewardToken).mulDivDown(REWARD_PRECISION, totalSupply);
        if (perShare == 0) return;

        if (_rewardPerShare[rewardToken] == 0) _allocatedTokens.push(rewardToken);
        _rewardPerShare[rewardToken] += perShare;
        // Rounded up (never above what is held) so the reserve always covers the sum of all claims
        reservedRewards[rewardToken] += perShare.mulDivUp(totalSupply, REWARD_PRECISION);
    }

    /// @dev Rewards allocated to the user but not paid out yet
    function _earned(address user, address rewardToken) internal view returns (uint256) {
        uint256 delta = _rewardPerShare[rewardToken] - _rewardPerSharePaid[user][rewardToken];
        return _pendingRewards[user][rewardToken] + delta.mulDivDown(balanceOf[user], REWARD_PRECISION);
    }

    /// @dev Locks in the user's allocated rewards. Must run before every balance change.
    function _settleRewards(address user) internal {
        uint256 length = _allocatedTokens.length;
        for (uint256 i = 0; i < length; i++) {
            address rewardToken = _allocatedTokens[i];
            _pendingRewards[user][rewardToken] = _earned(user, rewardToken);
            _rewardPerSharePaid[user][rewardToken] = _rewardPerShare[rewardToken];
        }
    }

    /// @dev Reduces the tracked deposits in proportion to the shares leaving the account.
    ///      Must run before the balance change.
    function _reduceTotalDeposited(address user, uint256 shares) internal returns (uint256 reduction) {
        reduction = userInfo[user].totalDeposited.mulDivDown(shares, balanceOf[user]);
        userInfo[user].totalDeposited -= reduction;
    }

    function _mint(address to, uint256 amount) internal {
        _settleRewards(to);
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        _settleRewards(from);
        balanceOf[from] -= amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    /// @notice Swaps a reward token to vault asset via Uniswap
    /// @param rewardToken Address of reward token to swap
    /// @param amount Amount to swap
    /// @return assetsObtained Amount of assets obtained after swap
    function _swapRewardToAsset(address rewardToken, uint256 amount) internal returns (uint256 assetsObtained) {
        address[] memory path = swapPaths[rewardToken];

        // If no path is configured, try default path via intermediate token
        if (path.length == 0) {
            path = _getDefaultSwapPath(rewardToken);
        }

        // If still no valid path, skip this token
        if (path.length < 2 || path[path.length - 1] != address(ASSET)) {
            return 0;
        }

        // Calculate minimum expected amount with slippage. A token without liquidity must not
        // block the others, so a failing quote is treated like a failing swap.
        uint256 amountOutMin;
        try UNISWAP_ROUTER.getAmountsOut(amount, path) returns (uint256[] memory amountsOut) {
            amountOutMin = (amountsOut[amountsOut.length - 1] * (10000 - maxSlippage)) / 10000;
        } catch (bytes memory reason) {
            emit RewardSwapFailed(rewardToken, amount, reason);
            return 0;
        }

        // Approve token for Uniswap router
        IERC20Compat(rewardToken).forceApprove(address(UNISWAP_ROUTER), amount);

        try
            UNISWAP_ROUTER.swapExactTokensForTokens(
                amount,
                amountOutMin,
                path,
                address(this),
                block.timestamp + 300 // 5 minutes deadline
            )
        returns (uint256[] memory amounts) {
            assetsObtained = amounts[amounts.length - 1];
            emit TokenSwapped(rewardToken, address(ASSET), amount, assetsObtained);
        } catch (bytes memory reason) {
            // If swap fails, surface it to off-chain keepers so backlogs are
            // visible instead of silently growing. The reward token stays in
            // this contract and can be retried on the next autoCompound.
            assetsObtained = 0;
            IERC20Compat(rewardToken).forceApprove(address(UNISWAP_ROUTER), 0);
            emit RewardSwapFailed(rewardToken, amount, reason);
        }
    }

    /// @notice Generates default swap path via intermediate token
    /// @param rewardToken Reward token to swap
    /// @return path Default swap path
    function _getDefaultSwapPath(address rewardToken) internal view returns (address[] memory path) {
        if (rewardToken == address(ASSET)) {
            // If it's already the asset, direct path
            path = new address[](1);
            path[0] = address(ASSET);
        } else if (rewardToken == INTERMEDIATE_TOKEN) {
            // If it's the intermediate token, direct swap to asset
            path = new address[](2);
            path[0] = rewardToken;
            path[1] = address(ASSET);
        } else {
            // Otherwise, swap via intermediate token
            path = new address[](3);
            path[0] = rewardToken;
            path[1] = INTERMEDIATE_TOKEN;
            path[2] = address(ASSET);
        }
    }

    /*///////////////////////////////////////////////////////////////
                            ERC20 FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    function transfer(address to, uint256 amount) external override nonReentrant returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external override nonReentrant returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    /// @dev Moves shares together with the matching part of totalDeposited. Rewards allocated so
    ///      far stay with the sender.
    function _transfer(address from, address to, uint256 amount) internal {
        if (to == address(0)) revert InvalidReceiver();
        if (amount > balanceOf[from]) revert InsufficientBalance();

        _settleRewards(from);
        _settleRewards(to);

        if (amount > 0) {
            uint256 movedDeposit = _reduceTotalDeposited(from, amount);
            userInfo[to].totalDeposited += movedDeposit;
            if (userInfo[to].depositTimestamp == 0) {
                userInfo[to].depositTimestamp = block.timestamp;
            }
        }

        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    function approve(address spender, uint256 amount) external override returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    /// @notice Returns the number of decimals
    function decimals() external view returns (uint8) {
        return DECIMALS;
    }

    /*///////////////////////////////////////////////////////////////
                           ADMIN FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Updates minimum threshold for auto-compound
    function setMinimumClaimThreshold(uint256 newThreshold) external onlyOwner {
        emit MinimumClaimThresholdUpdated(minimumClaimThreshold, newThreshold);
        minimumClaimThreshold = newThreshold;
    }

    /// @notice Updates maximum allowed slippage
    /// @param newSlippage New slippage in basis points (e.g., 300 = 3%)
    function setMaxSlippage(uint256 newSlippage) external onlyOwner {
        if (newSlippage > 5000) revert InvalidSlippage(); // Max 50%
        emit MaxSlippageUpdated(maxSlippage, newSlippage);
        maxSlippage = newSlippage;
    }

    /// @notice Configures swap path for a specific reward token
    /// @param rewardToken Address of reward token
    /// @param path Swap path to asset (must start with rewardToken and end with ASSET)
    function setSwapPath(address rewardToken, address[] calldata path) external onlyOwner {
        if (path.length < 2) revert InvalidSwapPath();
        if (path[0] != rewardToken) revert InvalidSwapPath();
        if (path[path.length - 1] != address(ASSET)) revert InvalidSwapPath();

        swapPaths[rewardToken] = path;
        emit SwapPathUpdated(rewardToken, path);
    }

    /// @notice Removes a configured swap path (uses default path)
    /// @param rewardToken Address of reward token
    function removeSwapPath(address rewardToken) external onlyOwner {
        delete swapPaths[rewardToken];
        address[] memory emptyPath = new address[](0);
        emit SwapPathUpdated(rewardToken, emptyPath);
    }

    /// @notice Tests a swap to verify it works
    /// @param rewardToken Token to test
    /// @param amount Amount to test
    /// @return amountOut Estimated output amount
    function testSwap(address rewardToken, uint256 amount) external view returns (uint256 amountOut) {
        address[] memory path = swapPaths[rewardToken];
        if (path.length == 0) {
            path = _getDefaultSwapPath(rewardToken);
        }

        if (path.length < 2) return 0;

        try UNISWAP_ROUTER.getAmountsOut(amount, path) returns (uint256[] memory amounts) {
            amountOut = amounts[amounts.length - 1];
        } catch {
            amountOut = 0;
        }
    }

    /// @notice Returns configured swap path for a token
    /// @param rewardToken Address of reward token
    /// @return path Configured swap path
    function getSwapPath(address rewardToken) external view returns (address[] memory path) {
        path = swapPaths[rewardToken];
        if (path.length == 0) {
            path = _getDefaultSwapPath(rewardToken);
        }
    }

    /// @notice Step 1 of a two-step ownership transfer. The current owner
    ///         nominates `newOwner`, who must then call `acceptOwnership` to
    ///         finalize. This guards against typo'd transfers locking out
    ///         admin functions.
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidNewOwner();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Step 2 of the ownership transfer. Must be called by the
    ///         pending owner.
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        address oldOwner = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferred(oldOwner, owner);
    }

    /// @notice Emergency function to recover stuck tokens
    /// @dev Cannot touch rewards that are reserved for users
    function emergencyWithdraw(address token, uint256 amount) external onlyOwner {
        if (amount > _unallocatedRewards(token)) revert InsufficientBalance();
        if (!IERC20(token).transfer(owner, amount)) revert TransferFailed();
    }

    /*///////////////////////////////////////////////////////////////
                        IAutoCompounder COMPATIBILITY
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns underlying asset address (for IAutoCompounder compatibility)
    function asset() external view returns (address) {
        return address(ASSET);
    }

    /// @notice Returns related vault address (for IAutoCompounder compatibility)
    function vault() external view returns (address) {
        return address(VAULT);
    }

    /// @notice ERC165 interface support check
    function supportsInterface(bytes4 interfaceId) public view virtual override returns (bool) {
        return interfaceId == type(IRewardsVaultAutoCompounder).interfaceId || super.supportsInterface(interfaceId);
    }
}
