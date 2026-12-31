// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";

import {ERC7540, ERC4626} from "./ERC7540.sol";
import {IERC7540} from "./interfaces/IERC7540.sol";
import {ERC7540_FilledRequest, ERC7540_Request} from "./types/ERC7540Types.sol";

import {FeeConfiguration} from "../common/FeeConfiguration.sol";
import {VaultAccounting} from "../common/VaultAccounting.sol";

/**
 * @title Async Vault
 * @author Hashgraph
 *
 * The contract which represents a custom Vault with async deposit/redeem support.
 */
contract AsyncVault is ERC7540, ERC20Permit, ERC165, FeeConfiguration, Ownable {
    using SafeERC20 for IERC20;
    using VaultAccounting for VaultAccounting.Rewards;
    using VaultAccounting for VaultAccounting.Lock;

    /// @notice Maximum allowed unlock duration to bound owner discretion.
    uint256 public constant MAX_LOCK_TIME = 365 days;

    /**
     * @dev Initializes contract with passed parameters.
     *
     * @param underlying_ The address of the asset token.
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
    ) payable ERC7540(underlying_) ERC20(name_, symbol_) ERC20Permit(name_) Ownable(msg.sender) {
        __FeeConfiguration_init(feeConfig_, vaultRewardController_, feeConfigController_);

        AsyncVaultData storage $ = _getAsyncVaultStorage();

        require(cliff_ <= MAX_LOCK_TIME && unlockDuration_ <= MAX_LOCK_TIME, "AsyncVault: lock too long");
        $.cliff = cliff_;
        $.unlockDuration = unlockDuration_;
    }

    /*///////////////////////////////////////////////////////////////
                        DEPOSIT/WITHDRAWAL LOGIC
    //////////////////////////////////////////////////////////////*/

    /**
     * @inheritdoc ERC7540
     */
    function requestDeposit(uint256 assets, address controller, address owner) public override {
        AsyncVaultData storage $ = _getAsyncVaultStorage();

        uint256 mintedShares = convertToShares(assets);
        super.requestDeposit(assets, controller, owner);
        require(mintedShares != 0, "AsyncVault: Zero shares");
        $.unclaimedDepositAssets += assets;
        // fulfill the request directly
        _fulfillDepositRequest(controller, assets, mintedShares, $.pendingDepositRequest, $.claimableDepositRequest);
    }

    /**
     * @dev Mints shares Vault shares to receiver by claiming the Request of the controller.
     *
     * @param assets The amount of staking token to send.
     * @param to The shares receiver.
     * @return shares The minted shares.
     */
    function deposit(uint256 assets, address to) public override returns (uint256 shares) {
        return deposit(assets, to, msg.sender);
    }

    /**
     * @dev Mints shares to receiver by claiming the Request of the controller.
     *
     * @param assets The assets to deposit.
     * @param to The shares receiver.
     * @param controller The Request controller.
     * @return shares The shares amount.
     */
    function deposit(uint256 assets, address to, address controller) public override returns (uint256 shares) {
        shares = super.deposit(assets, to, controller);
    }

    /**
     * @dev Mints shares to receiver by claiming the Request of the controller.
     *
     * @param shares The shares amount to mint.
     * @param to The shares receiver.
     * @return assets The assets amount.
     */
    function mint(uint256 shares, address to) public override returns (uint256 assets) {
        return mint(shares, to, msg.sender);
    }

    /**
     * @dev Mints shares to receiver by claiming the Request of the controller.
     *
     * @param shares The shares amount to mint.
     * @param to The shares receiver.
     * @param controller The request controller.
     * @return assets The assets amount.
     */
    function mint(uint256 shares, address to, address controller) public override returns (uint256 assets) {
        assets = super.mint(shares, to, controller);
    }

    /**
     * @inheritdoc ERC7540
     */
    function requestRedeem(uint256 shares, address controller, address owner) public override {
        require(shares != 0, "AsyncVault: Invalid shares amount");
        require(controller != address(0) && owner != address(0), "AsyncVault: Invalid owner address");

        AsyncVaultData storage $ = _getAsyncVaultStorage();

        // The shares are taken from `owner`, so only the owner or an operator may request this
        if (msg.sender != owner && !$.isOperator[owner][msg.sender]) revert InvalidController();

        // Enforce the lock at request time, against the share-holding owner.
        // The downstream `redeem`/`withdraw` claim path defers to the parent's
        // claimableRedeemRequest accounting so an operator can finalize the
        // request on the user's behalf without re-checking the lock.
        require(unlockedOf(owner) >= shares, "AsyncVault: shares are locked");

        super.requestRedeem(shares, controller, owner);
        _fulfillRedeemRequest(
            controller,
            shares,
            convertToAssets(shares),
            $.pendingRedeemRequest,
            $.claimableRedeemRequest
        );
    }

    /**
     * @dev Redeems shares for assets, ensuring all settled requests are fulfilled.
     *
     * @param shares The amount of shares to redeem.
     * @param receiver The assets receiver.
     * @param controller The redemption controller.
     * @return assets The amount of assets redeemed.
     */
    function redeem(uint256 shares, address receiver, address controller) public override returns (uint256 assets) {
        return super.redeem(shares, receiver, controller);
    }

    /**
     * @dev Withdraws assets, ensuring all settled requests are fulfilled.
     *
     * @param assets The amount of assets to withdraw.
     * @param receiver The assets receiver.
     * @param controller The withdrawal controller.
     * @return shares The amount of shares burned.
     */
    function withdraw(uint256 assets, address receiver, address controller) public override returns (uint256 shares) {
        return super.withdraw(assets, receiver, controller);
    }

    /**
     * @dev Sets shares lock time.
     *
     * @param time The lock period.
     */
    function setSharesLockTime(uint32 time) external onlyOwner {
        require(time <= MAX_LOCK_TIME, "AsyncVault: lock too long");
        AsyncVaultData storage $ = _getAsyncVaultStorage();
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
        require(from == address(0) || to == address(0), "AsyncVault: transfers disabled");

        AsyncVaultData storage $ = _getAsyncVaultStorage();
        if (to != address(0)) {
            $.rewards.settleAll(to, balanceOf(to));
            $.locks[to].lock(value, $.cliff, $.unlockDuration);
        } else if (from != address(this)) {
            _recordExit(from, value);
        }

        super._update(from, to, value);
    }

    /**
     * @dev Moves the shares into escrow. From here on they no longer vest or earn rewards.
     */
    function _requestRedeem(
        uint256 shares,
        address controller,
        address owner,
        address source
    ) internal override {
        _recordExit(source, shares);
        ERC20._update(source, address(this), shares);
        emit RedeemRequested(controller, owner, source, shares);
    }

    /**
     * @dev Releases the assets of a deposit request into the vault as its shares are minted.
     */
    function _deposit(
        uint256 assets,
        uint256 shares,
        address receiver,
        address controller,
        mapping(address => ERC7540_FilledRequest) storage claimableDepositRequest
    ) internal override returns (uint256 sharesReturn, uint256 assetsReturn) {
        _getAsyncVaultStorage().unclaimedDepositAssets -= assets;
        return super._deposit(assets, shares, receiver, controller, claimableDepositRequest);
    }

    /**
     * @dev Assets backing the existing shares. Deposits whose shares are not minted yet are
     *      excluded, otherwise they would inflate the price paid to redeeming holders.
     */
    function totalAssets() public view override returns (uint256) {
        return super.totalAssets() - _getAsyncVaultStorage().unclaimedDepositAssets;
    }

    /**
     * @dev Settles rewards and releases vested shares before they leave the account.
     */
    function _recordExit(address account, uint256 shares) internal {
        AsyncVaultData storage $ = _getAsyncVaultStorage();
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
        require(_amount != 0, "AsyncVault: Amount can't be zero");
        require(_token != asset() && _token != address(this), "AsyncVault: Reward and Staking tokens cannot be same");
        require(_token != address(0), "AsyncVault: Invalid reward token");
        // Shares in escrow for a redemption no longer earn rewards
        uint256 shares = totalSupply() - balanceOf(address(this));
        require(shares != 0, "AsyncVault: No shares minted yet");

        _getAsyncVaultStorage().rewards.distribute(_token, _amount, shares);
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
        VaultAccounting.Rewards storage rewards = _getAsyncVaultStorage().rewards;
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
        _getAsyncVaultStorage().rewards.pending[account][rewardToken] -= amount;

        amount = _deductFee(rewardToken, amount);
        IERC20(rewardToken).safeTransfer(receiver, amount);

        emit RewardClaimed(rewardToken, receiver, amount);
    }

    /**
     * @dev Claims all pending reward tokens for the caller.
     *
     * @param _startPosition The starting index in the reward token list from which to begin claiming rewards.
     * @param _receiver The reward receiver.
     * @return The index of the start position after the last claimed reward and the total number of reward tokens.
     */
    function claimAllReward(uint256 _startPosition, address _receiver) public returns (uint256, uint256) {
        VaultAccounting.Rewards storage rewards = _getAsyncVaultStorage().rewards;
        address sender = _msgSender();

        uint256 rewardTokensSize = rewards.tokens.length;
        require(rewardTokensSize != 0, "AsyncVault: No reward tokens exist");

        for (uint256 i = _startPosition; i < rewardTokensSize; i++) {
            address rewardToken = rewards.tokens[i];

            rewards.settle(sender, rewardToken, balanceOf(sender));
            uint256 reward = rewards.pending[sender][rewardToken];
            if (reward == 0) continue;

            _payReward(rewardToken, sender, _receiver, reward);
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
        return _getAsyncVaultStorage().rewards.earned(_user, _rewardToken, balanceOf(_user));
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
        return _getAsyncVaultStorage().locks[account].unlocked();
    }

    /**
     * @dev Returns all unclaimed rewards of a user before fees.
     *
     * @param _user The user address.
     * @return _rewards The rewards array.
     */
    function getAllRewards(address _user) public view returns (uint256[] memory _rewards) {
        AsyncVaultData storage $ = _getAsyncVaultStorage();

        uint256 rewardsSize = $.rewards.tokens.length;
        _rewards = new uint256[](rewardsSize);

        for (uint256 i = 0; i < rewardsSize; i++) {
            _rewards[i] = getUserReward(_user, $.rewards.tokens[i]);
        }
    }

    /**
     * @dev Returns the max possible amount of shares to redeem against a
     *      fulfilled redemption request. The lock is enforced at
     *      `requestRedeem` time, so this defers to ERC7540's claimable accounting.
     */
    function maxRedeem(address owner) public view virtual override returns (uint256) {
        return super.maxRedeem(owner);
    }

    /**
     * @dev Returns the max possible amount of assets to withdraw against a
     *      fulfilled redemption request.
     */
    function maxWithdraw(address owner) public view virtual override returns (uint256 assets) {
        return super.maxWithdraw(owner);
    }

    /**
     * @dev Returns reward tokens addresses.
     *
     * @return Reward tokens.
     */
    function getRewardTokens() public view returns (address[] memory) {
        return _getAsyncVaultStorage().rewards.tokens;
    }

    /**
     * @dev See {IERC165-supportsInterface}.
     */
    function supportsInterface(bytes4 interfaceId) public view override(AccessControl, ERC165) returns (bool) {
        return interfaceId == type(IERC7540).interfaceId || super.supportsInterface(interfaceId);
    }
    
    /**
     * necessary override
     */
    function decimals() public view override(ERC20, ERC4626) returns (uint8) {
        return super.decimals();
    }
}
