// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;
pragma abicoder v2;

import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {FeeConfiguration} from "../common/FeeConfiguration.sol";
import {VaultAccounting} from "../common/VaultAccounting.sol";

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BasicVaultStorage} from "./BasicVaultStorage.sol";

/**
 * @title Basic Vault
 * @author Hashgraph
 *
 * The contract which represents a custom Vault.
 */
contract BasicVault is BasicVaultStorage, ERC20Permit, ERC4626, ERC165, FeeConfiguration, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using VaultAccounting for VaultAccounting.Rewards;
    using VaultAccounting for VaultAccounting.Lock;

    /// @notice Maximum allowed unlock duration to bound owner discretion.
    uint256 public constant MAX_LOCK_TIME = 365 days;

    /**
     * @dev Initializes contract with passed parameters.
     *
     * @param underlying_ The address of the _asset token.
     * @param name_ The share token name.
     * @param symbol_ The share token symbol.
     * @param feeConfig_ The fee configuration struct.
     * @param vaultRewardController_ The Vault reward controller user.
     * @param feeConfigController_ The fee config controller user.
     * @param cliff_ The cliff date expressed in seconds.
     * @param unlockDuration_ The unlock duration expressed in seconds.
     */
    constructor(
        IERC20 underlying_,
        string memory name_,
        string memory symbol_,
        FeeConfig memory feeConfig_,
        address vaultRewardController_,
        address feeConfigController_,
        uint32 cliff_,
        uint32 unlockDuration_
    ) payable ERC20(name_, symbol_) ERC20Permit(name_) ERC4626(underlying_) Ownable(msg.sender) {
        BasicVaultData storage $ = _getBasicVaultStorage();

        __FeeConfiguration_init(feeConfig_, vaultRewardController_, feeConfigController_);

        require(cliff_ <= MAX_LOCK_TIME && unlockDuration_ <= MAX_LOCK_TIME, "BasicVault: lock too long");
        $.cliff = cliff_;
        $.unlockDuration = unlockDuration_;
    }

    /*///////////////////////////////////////////////////////////////
                        DEPOSIT/WITHDRAWAL LOGIC
    //////////////////////////////////////////////////////////////*/

    /**
     * @dev Deposits staking token to the Vault and returns shares.
     *
     * @param assets The amount of staking token to send.
     * @param receiver The shares receiver address.
     * @return shares The amount of shares to receive.
     */
    function deposit(uint256 assets, address receiver) public override nonReentrant returns (uint256 shares) {
        require(receiver != address(0), "HederaVault: Invalid receiver address");

        uint256 maxAssets = maxDeposit(receiver);
        if (assets > maxAssets) {
            revert ERC4626ExceededMaxDeposit(receiver, assets, maxAssets);
        }

        require((shares = previewDeposit(assets)) != 0, "HederaVault: Zero shares");
        _deposit(_msgSender(), receiver, assets, shares);
    }

    /**
     * @dev Mints shares to receiver by depositing assets of underlying tokens.
     *
     * @param shares The amount of shares to send.
     * @param receiver The receiver of tokens.
     * @return assets The amount of tokens to receive.
     */
    function mint(uint256 shares, address receiver) public override nonReentrant returns (uint256 assets) {
        require(receiver != address(0), "HederaVault: Invalid receiver address");

        uint256 maxShares = maxMint(receiver);
        if (shares > maxShares) {
            revert ERC4626ExceededMaxMint(receiver, shares, maxShares);
        }

        require((assets = previewMint(shares)) != 0, "HederaVault: Zero shares");
        _deposit(_msgSender(), receiver, assets, shares);
    }

    /**
     * @dev Burns shares from owner and sends assets of underlying tokens to receiver.
     *
     * @param assets The amount of assets.
     * @param receiver The staking token receiver.
     * @param owner The owner of shares.
     * @return shares The amount of shares to burn.
     */
    function withdraw(
        uint256 assets,
        address receiver,
        address owner
    ) public override nonReentrant returns (uint256 shares) {
        require(receiver != address(0), "HederaVault: Invalid receiver address");

        uint256 maxAssets = maxWithdraw(owner);
        if (assets > maxAssets) {
            revert ERC4626ExceededMaxWithdraw(owner, assets, maxAssets);
        }

        require((shares = previewWithdraw(assets)) != 0, "HederaVault: Zero shares");
        _withdraw(_msgSender(), receiver, owner, assets, shares);
    }

    /**
     * @dev Redeems shares for underlying assets.
     *
     * @param shares The amount of shares.
     * @param receiver The staking token receiver.
     * @param owner The shares owner.
     * @return assets The amount of shares to burn.
     */
    function redeem(
        uint256 shares,
        address receiver,
        address owner
    ) public override nonReentrant returns (uint256 assets) {
        require(receiver != address(0), "HederaVault: Invalid receiver address");

        uint256 maxShares = maxRedeem(owner);
        if (shares > maxShares) {
            revert ERC4626ExceededMaxRedeem(owner, shares, maxShares);
        }

        require((assets = previewRedeem(shares)) != 0, "HederaVault: Zero assets");
        _withdraw(_msgSender(), receiver, owner, assets, shares);
    }

    /**
     * @dev Sets shares lock time.
     *
     * @param time The lock period.
     */
    function setSharesLockTime(uint32 time) external onlyOwner {
        require(time <= MAX_LOCK_TIME, "BasicVault: lock too long");
        BasicVaultData storage $ = _getBasicVaultStorage();

        $.unlockDuration = time;
        emit SetSharesLockTime(time);
    }

    /*///////////////////////////////////////////////////////////////
                         INTERNAL HOOKS LOGIC
    //////////////////////////////////////////////////////////////*/

    /**
     * @dev Keeps rewards and vesting in sync with the share balances. Transfers are disabled,
     *      because the vesting schedule belongs to the depositor; only mints and burns pass.
     */
    function _update(address from, address to, uint256 value) internal virtual override(ERC20) {
        require(from == address(0) || to == address(0), "BasicVault: transfers disabled");

        BasicVaultData storage $ = _getBasicVaultStorage();
        if (to != address(0)) {
            $.rewards.settleAll(to, balanceOf(to));
            $.locks[to].lock(value, $.cliff, $.unlockDuration);
        } else {
            _recordExit(from, value);
        }

        super._update(from, to, value);
    }

    /**
     * @dev Settles rewards and releases vested shares before they leave the account.
     */
    function _recordExit(address account, uint256 shares) internal {
        BasicVaultData storage $ = _getBasicVaultStorage();
        $.rewards.settleAll(account, balanceOf(account));
        $.locks[account].release(shares);
    }

    /*///////////////////////////////////////////////////////////////
                        REWARDS LOGIC
    //////////////////////////////////////////////////////////////*/

    /**
     * @dev Adds reward to the Vault.
     *
     * @param _token The reward token address.
     * @param _amount The amount of reward token to add.
     */
    function addReward(address _token, uint256 _amount) external payable onlyRole(VAULT_REWARD_CONTROLLER_ROLE) {
        require(_amount != 0, "HederaVault: Amount can't be zero");
        require(_token != asset() && _token != address(this), "HederaVault: Reward and Staking tokens cannot be same");
        require(_token != address(0), "HederaVault: Invalid reward token");
        uint256 shares = totalSupply();
        require(shares != 0, "HederaVault: No shares minted yet");

        _getBasicVaultStorage().rewards.distribute(_token, _amount, shares);
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _amount);

        emit RewardAdded(_token, _amount);
    }

    /**
     * @dev Claims exact reward for the caller.
     *
     * @param rewardToken The address of reward to claim.
     * @param receiver The reward receiver.
     * @param amount The amount to claim.
     */
    function claimExactReward(address rewardToken, address receiver, uint256 amount) public {
        VaultAccounting.Rewards storage rewards = _getBasicVaultStorage().rewards;
        address sender = _msgSender();

        require(rewards.exists[rewardToken], "HederaVault: Incorrect reward token");

        rewards.settle(sender, rewardToken, balanceOf(sender));
        require(
            rewards.pending[sender][rewardToken] >= amount,
            "HederaVault: Actual reward is less than passed"
        );

        _payReward(rewardToken, sender, receiver, amount);
    }

    /**
     * @dev Pays out settled rewards, deducting the fee in the same reward token.
     */
    function _payReward(address rewardToken, address account, address receiver, uint256 amount) private {
        _getBasicVaultStorage().rewards.pending[account][rewardToken] -= amount;

        amount = _deductFee(rewardToken, amount);
        IERC20(rewardToken).safeTransfer(receiver, amount);

        emit RewardClaimed(rewardToken, receiver, amount);
    }

    /**
     * @dev Claims all pending reward tokens for the caller.
     *
     * @param _startPosition The starting index in the reward token list from which to begin claiming rewards.
     * @return The index of the start position after the last claimed reward and the total number of reward tokens.
     */
    function claimAllReward(uint256 _startPosition, address receiver) public returns (uint256, uint256) {
        VaultAccounting.Rewards storage rewards = _getBasicVaultStorage().rewards;
        address sender = _msgSender();

        uint256 rewardTokensSize = rewards.tokens.length;
        require(rewardTokensSize != 0, "HederaVault: No reward tokens exist");

        for (uint256 i = _startPosition; i < rewardTokensSize; i++) {
            address rewardToken = rewards.tokens[i];

            rewards.settle(sender, rewardToken, balanceOf(sender));
            uint256 reward = rewards.pending[sender][rewardToken];
            if (reward == 0) continue;

            _payReward(rewardToken, sender, receiver, reward);
        }
        return (_startPosition, rewardTokensSize);
    }

    /**
     * @dev Returns the unclaimed rewards of a user before fees.
     *
     * @param _user The user address.
     * @param _rewardToken The reward address.
     * @return unclaimedAmount The calculated rewards.
     */
    function getUserReward(address _user, address _rewardToken) public view returns (uint256 unclaimedAmount) {
        return _getBasicVaultStorage().rewards.earned(_user, _rewardToken, balanceOf(_user));
    }

    /**
     * @dev Returns the amount of locked shares.
     *
     * @param account The user address.
     * @return The amount of locked shares.
     */
    function lockedOf(address account) public view returns (uint256) {
        return balanceOf(account) - unlockedOf(account);
    }

    /**
     * @dev Returns the amount of unlocked shares.
     *
     * @param account The user address.
     * @return The amount of unlocked shares.
     */
    function unlockedOf(address account) public view returns (uint256) {
        return _getBasicVaultStorage().locks[account].unlocked();
    }

    /**
     * @dev Returns all unclaimed rewards of a user before fees.
     *
     * @param _user The user address.
     * @return _rewards The rewards array.
     */
    function getAllRewards(address _user) public view returns (uint256[] memory _rewards) {
        BasicVaultData storage $ = _getBasicVaultStorage();

        uint256 rewardsSize = $.rewards.tokens.length;
        _rewards = new uint256[](rewardsSize);

        for (uint256 i = 0; i < rewardsSize; i++) {
            _rewards[i] = getUserReward(_user, $.rewards.tokens[i]);
        }
    }

    /** @dev See {IERC4626-maxWithdraw}. */
    function maxWithdraw(address owner) public view virtual override returns (uint256) {
        return _convertToAssets(unlockedOf(owner), Math.Rounding.Floor);
    }

    /** @dev See {IERC4626-maxRedeem}. */
    function maxRedeem(address owner) public view virtual override returns (uint256) {
        return unlockedOf(owner);
    }

    /**
     * @return The cliff time of the token vesting.
     */
    function cliff() external view returns (uint32) {
        BasicVaultData storage $ = _getBasicVaultStorage();
        return $.cliff;
    }

    /**
     * @return The unlock duration of the token vesting.
     */
    function unlockDuration() external view returns (uint32) {
        BasicVaultData storage $ = _getBasicVaultStorage();
        return $.unlockDuration;
    }

    /**
     * @dev Returns reward tokens addresses.
     *
     * @return Reward tokens.
     */
    function getRewardTokens() public view returns (address[] memory) {
        BasicVaultData storage $ = _getBasicVaultStorage();
        return $.rewards.tokens;
    }

    /**
     * @dev See {IERC165-supportsInterface}.
     */
    function supportsInterface(bytes4 interfaceId) public view virtual override(AccessControl, ERC165) returns (bool) {
        return interfaceId == type(IERC4626).interfaceId || super.supportsInterface(interfaceId);
    }

    /**
     * necessary override
     */
    function decimals() public view override(ERC20, ERC4626) returns (uint8) {
        return super.decimals();
    }
}
