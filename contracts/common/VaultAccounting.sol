// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {FixedPointMathLib} from "../math/FixedPointMathLib.sol";

/**
 * @title Vault Accounting
 * @author Hashgraph
 *
 * Reward and vesting bookkeeping shared by the ERC4626 and ERC7540 vaults.
 *
 * All amounts are vault shares. The vaults call {increase} and {decrease} from the ERC20 balance
 * hooks, always before the balance changes, so the bookkeeping cannot drift from the balances no
 * matter who the caller, receiver or owner of an operation is.
 */
library VaultAccounting {
    using FixedPointMathLib for uint256;

    /// @dev Upper bound for reward tokens, keeps every balance change within the block gas limit.
    uint256 internal constant MAX_REWARD_TOKENS = 10;

    uint256 private constant PRECISION = 1e18;

    struct Rewards {
        // Registered reward tokens
        address[] tokens;
        mapping(address token => bool) exists;
        // Cumulative reward per share since inception
        mapping(address token => uint256) perShare;
        // Value of `perShare` up to which the user has been credited
        mapping(address user => mapping(address token => uint256)) perSharePaid;
        // Rewards credited to the user but not claimed yet
        mapping(address user => mapping(address token => uint256)) pending;
    }

    struct Lock {
        // Shares that finished vesting before the current schedule started
        uint256 vested;
        // Shares subject to the current schedule...
        uint256 locked;
        // ...of which this many have already been withdrawn
        uint256 released;
        // Linear vesting starts at `cliffEnd` and takes `duration` seconds
        uint256 cliffEnd;
        uint256 duration;
    }

    /// @dev Thrown when a new reward token would exceed the limit
    error MaxRewardTokensAmount();

    /// @dev Thrown when a reward is too small to be distributed over all shares
    error RewardTooSmall();

    /*///////////////////////////////////////////////////////////////
                               REWARDS
    //////////////////////////////////////////////////////////////*/

    /// @dev Distributes `amount` of `token` over `shares`.
    function distribute(Rewards storage self, address token, uint256 amount, uint256 shares) internal {
        uint256 delta = amount.mulDivDown(PRECISION, shares);
        if (delta == 0) revert RewardTooSmall();

        if (!self.exists[token]) {
            if (self.tokens.length >= MAX_REWARD_TOKENS) revert MaxRewardTokensAmount();
            self.exists[token] = true;
            self.tokens.push(token);
        }
        self.perShare[token] += delta;
    }

    /// @dev Unclaimed rewards of a user holding `balance` shares.
    function earned(
        Rewards storage self,
        address user,
        address token,
        uint256 balance
    ) internal view returns (uint256) {
        uint256 delta = self.perShare[token] - self.perSharePaid[user][token];
        return self.pending[user][token] + balance.mulDivDown(delta, PRECISION);
    }

    /// @dev Credits the user with the rewards of one token.
    function settle(Rewards storage self, address user, address token, uint256 balance) internal {
        self.pending[user][token] = earned(self, user, token, balance);
        self.perSharePaid[user][token] = self.perShare[token];
    }

    /// @dev Credits the user with the rewards of all tokens. Must run before every balance change.
    function settleAll(Rewards storage self, address user, uint256 balance) internal {
        uint256 length = self.tokens.length;
        for (uint256 i = 0; i < length; i++) {
            settle(self, user, self.tokens[i], balance);
        }
    }

    /*///////////////////////////////////////////////////////////////
                               VESTING
    //////////////////////////////////////////////////////////////*/

    /// @dev Shares of the current schedule vested so far, including those already released.
    function _scheduleVested(Lock storage self) private view returns (uint256) {
        if (block.timestamp < self.cliffEnd) return 0;

        uint256 elapsed = block.timestamp - self.cliffEnd;
        if (elapsed >= self.duration) return self.locked;
        return (self.locked * elapsed) / self.duration;
    }

    /// @dev Shares that can be withdrawn right now.
    function unlocked(Lock storage self) internal view returns (uint256) {
        return self.vested + _scheduleVested(self) - self.released;
    }

    /**
     * @dev Adds shares with the given cliff and duration.
     *
     * Shares that are vested stay withdrawable. The still locked rest is merged with the new
     * shares into one schedule whose remaining cliff and duration are the averages weighted by
     * amount. A dust deposit therefore cannot extend the lock of an existing position, a large
     * deposit cannot profit from an old one, and changes of the vault's lock time affect new
     * deposits only.
     */
    function lock(Lock storage self, uint256 shares, uint256 cliff, uint256 duration) internal {
        uint256 scheduleVested = _scheduleVested(self);
        uint256 remaining = self.locked - scheduleVested;
        uint256 total = remaining + shares;
        if (total == 0) return;

        uint256 cliffLeft;
        uint256 durationLeft = self.duration;
        if (block.timestamp < self.cliffEnd) {
            cliffLeft = self.cliffEnd - block.timestamp;
        } else if (remaining > 0) {
            durationLeft -= block.timestamp - self.cliffEnd;
        }

        self.vested += scheduleVested - self.released;
        self.released = 0;
        self.locked = total;
        self.cliffEnd = block.timestamp + (cliffLeft * remaining + cliff * shares) / total;
        self.duration = (durationLeft * remaining + duration * shares) / total;
    }

    /// @dev Removes withdrawn shares. The caller must have checked them against {unlocked}.
    function release(Lock storage self, uint256 shares) internal {
        uint256 fromVested = shares < self.vested ? shares : self.vested;
        self.vested -= fromVested;
        self.released += shares - fromVested;
    }
}
