import { expect } from "chai";
import { ethers } from "hardhat";
import { loadFixture, time } from "@nomicfoundation/hardhat-network-helpers";

const e = ethers.parseEther;
const DAY = 24 * 3600;
const DELAY = 3601;

/** Regression tests for the Halborn findings on RewardsVault4626 and RewardsVaultAutoCompounder. */
describe("Audit regressions - V2 vault and auto-compounder", function () {
    async function deploy(lockPeriod: number) {
        const [owner, alice, bob, eve] = await ethers.getSigners();
        const Token = await ethers.getContractFactory("MockERC20");
        const asset = await Token.deploy("Asset", "AST", 18);
        const reward = await Token.deploy("Reward", "RWD", 18);
        const router = await (await ethers.getContractFactory("MockUniswapV2Router")).deploy();
        const vault = await (
            await ethers.getContractFactory("RewardsVault4626")
        ).deploy(asset, "Vault", "VLT", 18, lockPeriod, owner);
        const ac = await (
            await ethers.getContractFactory("RewardsVaultAutoCompounder")
        ).deploy(vault, "AC", "AC", 1, router, asset, 300);

        for (const user of [owner, alice, bob, eve]) {
            await asset.mint(user, e("1000000"));
            await asset.connect(user).approve(vault, ethers.MaxUint256);
            await asset.connect(user).approve(ac, ethers.MaxUint256);
        }
        await reward.mint(owner, e("1000000"));
        await reward.approve(vault, ethers.MaxUint256);
        await asset.mint(router, e("1000000"));
        return { owner, alice, bob, eve, asset, reward, router, vault, ac, Token };
    }
    const unlocked = () => deploy(0);
    const locked = () => deploy(30 * DAY);

    describe("RewardsVault4626", function () {
        it("does not pay historical rewards on shares deposited later", async function () {
            const { vault, reward, alice, bob } = await loadFixture(unlocked);
            // Bob's position is so small that his share of the reward rounds to zero
            await vault.connect(alice).deposit(10n ** 6n, alice);
            await vault.connect(bob).deposit(1, bob);
            await time.increase(DELAY);
            await vault.addReward(reward, 1000);

            await vault.connect(bob).deposit(10n ** 6n, bob);
            await time.increase(DELAY);
            expect(await vault.getClaimableReward(bob, reward)).to.equal(0);
            expect(await vault.getClaimableReward(alice, reward)).to.be.closeTo(1000, 1);
            await vault.connect(alice).claimAllRewards();
        });

        it("does not pay rewards for a top-up made inside the eligibility window", async function () {
            const { vault, reward, alice, bob } = await loadFixture(unlocked);
            await vault.connect(alice).deposit(e("100"), alice);
            await vault.connect(bob).deposit(e("100"), bob);
            await vault.addReward(reward, e("100"));
            await vault.connect(bob).deposit(e("900"), bob);

            await time.increase(DELAY);
            expect(await vault.getClaimableReward(bob, reward)).to.equal(e("50"));
            await vault.connect(bob).claimAllRewards();
            await vault.connect(alice).claimAllRewards();
            expect(await reward.balanceOf(vault)).to.equal(0);
        });

        it("cannot be frontrun through an aged dust position", async function () {
            const { vault, reward, alice, eve } = await loadFixture(unlocked);
            await vault.connect(alice).deposit(e("1000"), alice);
            await vault.connect(eve).deposit(1, eve);
            await time.increase(30 * DAY);

            await vault.connect(eve).deposit(e("99000"), eve);
            await vault.addReward(reward, e("1000"));
            expect(await vault.getClaimableReward(eve, reward)).to.equal(0);

            const shares = await vault.balanceOf(eve);
            await expect(vault.connect(eve).redeem(shares, eve, eve)).to.emit(vault, "RewardForfeited");
            expect(await reward.balanceOf(eve)).to.equal(0);

            await time.increase(DELAY);
            expect(await vault.getClaimableReward(eve, reward)).to.equal(0);
            // The forfeited part goes back to the honest holder
            expect(await vault.getClaimableReward(alice, reward)).to.be.closeTo(e("1000"), 10n ** 6n);
            await vault.connect(alice).claimAllRewards();
        });

        it("forfeits unvested rewards on transfer as well", async function () {
            const { vault, reward, alice, bob, eve } = await loadFixture(unlocked);
            await vault.connect(alice).deposit(e("1000"), alice);
            await time.increase(DELAY);
            await vault.connect(eve).deposit(e("1000"), eve);
            await vault.addReward(reward, e("100"));

            await vault.connect(eve).transfer(bob, e("1000"));
            await vault.connect(bob).redeem(e("1000"), bob, bob);
            await time.increase(DELAY);
            await vault.connect(eve).claimAllRewards();
            await vault.connect(bob).claimAllRewards();
            expect(await reward.balanceOf(eve)).to.equal(0);
            expect(await reward.balanceOf(bob)).to.equal(0);
            expect(await vault.getClaimableReward(alice, reward)).to.be.closeTo(e("100"), 10n ** 4n);
        });

        it("dust deposits cannot delay another user's rewards or extend the lock", async function () {
            const { vault, reward, alice, eve } = await loadFixture(locked);
            await vault.connect(alice).deposit(e("1000"), alice);
            await time.increase(DELAY + 10);
            await vault.addReward(reward, e("10"));
            const unlockIn = await vault.getTimeUntilUnlock(alice);
            await vault.connect(eve).deposit(1, alice);
            await vault.addReward(reward, e("10"));
            expect(await vault.getClaimableReward(alice, reward)).to.be.closeTo(e("10"), 10n ** 4n);
            expect(await vault.getTimeUntilUnlock(alice)).to.be.lessThan(unlockIn);
        });

        it("cannot bypass the lock or claim old rewards from a fresh address", async function () {
            const { vault, reward, alice, eve } = await loadFixture(locked);
            await vault.connect(alice).deposit(e("1000"), alice);
            await time.increase(DELAY);
            await vault.addReward(reward, e("100"));
            await expect(vault.connect(alice).transfer(eve, e("1000"))).to.be.revertedWith("Shares are locked");

            await time.increase(30 * DAY);
            await vault.connect(alice).transfer(eve, e("1000"));
            expect(await reward.balanceOf(alice)).to.equal(e("100"));
            expect(await vault.getClaimableReward(eve, reward)).to.equal(0);
        });
    });

    describe("RewardsVaultAutoCompounder", function () {
        it("pays a user's reward share only once and reserves the rest for the others", async function () {
            const { vault, ac, reward, alice, bob } = await loadFixture(unlocked);
            await ac.connect(alice).deposit(e("500"), alice);
            await ac.connect(bob).deposit(e("500"), bob);
            await time.increase(DELAY);
            await vault.addReward(reward, e("100"));

            await ac.connect(alice).claimUserRewards();
            await ac.connect(alice).claimUserRewards();
            expect(await reward.balanceOf(alice)).to.equal(e("50"));

            // Bob's reserved half is neither compounded for everybody nor withdrawable by the owner
            await ac.autoCompound();
            expect(await ac.exchangeRate()).to.equal(e("1"));
            await expect(ac.emergencyWithdraw(reward, 1)).to.be.revertedWithCustomError(ac, "InsufficientBalance");
            expect((await ac.getUserReward(bob)).amounts[0]).to.equal(e("50"));
            await ac.connect(bob).claimUserRewards();
            expect(await reward.balanceOf(bob)).to.equal(e("50"));
        });

        it("lets reserved rewards be compounded for a passive holder", async function () {
            const { vault, ac, reward, alice, bob, eve } = await loadFixture(unlocked);
            await ac.connect(alice).deposit(e("500"), alice);
            await ac.connect(bob).deposit(e("500"), bob);
            await time.increase(DELAY);
            await vault.addReward(reward, e("100"));
            await ac.connect(alice).claimUserRewards();

            await expect(ac.connect(eve).compoundUserRewards(bob)).to.be.revertedWithCustomError(ac, "NotOwner");
            await ac.compoundUserRewards(bob);
            expect(await ac.assetsOf(bob)).to.equal(e("550"));
            expect(await ac.assetsOf(alice)).to.equal(e("500"));
            expect(await ac.reservedRewards(reward)).to.equal(0);
        });

        it("keeps rewards and deposits consistent across share transfers", async function () {
            const { vault, ac, reward, alice, bob, eve } = await loadFixture(unlocked);
            await ac.connect(alice).deposit(e("1000"), alice);
            await ac.connect(eve).deposit(e("1000"), eve);
            await time.increase(DELAY);
            await vault.addReward(reward, e("200"));
            await ac.connect(eve).claimUserRewards();

            await ac.connect(alice).transfer(bob, e("900"));
            expect((await ac.getUserInfo(alice)).totalDeposited).to.equal(e("100"));
            expect((await ac.getUserInfo(bob)).totalDeposited).to.equal(e("900"));

            await ac.connect(bob).claimUserRewards();
            expect(await reward.balanceOf(bob)).to.equal(0);
            await ac.connect(alice).claimUserRewards();
            expect(await reward.balanceOf(alice)).to.equal(e("100"));
        });

        it("withdraws in parts after appreciation, before and after a transfer", async function () {
            const { vault, ac, reward, router, asset, alice, bob } = await loadFixture(unlocked);
            await router.setExchangeRate(reward, asset, e("20"));
            await ac.connect(alice).deposit(e("1000"), alice);
            await time.increase(DELAY);
            await vault.addReward(reward, e("100"));
            await ac.autoCompound();
            expect(await ac.exchangeRate()).to.equal(e("3"));

            await ac.connect(alice).withdraw(e("500"), alice);
            await ac.connect(alice).transfer(bob, e("400"));
            await ac.connect(alice).redeem(e("50"), alice, alice);
            await ac.connect(alice).withdraw(e("50"), alice);
            await ac.connect(bob).withdraw(e("400"), bob);
            expect(await ac.totalSupply()).to.equal(0);
            expect(await asset.balanceOf(bob)).to.equal(e("1001200"));
        });

        it("respects allowances on transferFrom", async function () {
            const { ac, alice, bob } = await loadFixture(unlocked);
            await ac.connect(alice).deposit(e("10"), alice);
            await expect(ac.connect(bob).transferFrom(alice, bob, 1)).to.be.reverted;
            await ac.connect(alice).approve(bob, 5);
            await ac.connect(bob).transferFrom(alice, bob, 5);
            expect(await ac.balanceOf(bob)).to.equal(5);
            expect(await ac.allowance(alice, bob)).to.equal(0);
        });

        it("compounds earned rewards before pricing a new deposit", async function () {
            const { vault, ac, reward, alice, eve } = await loadFixture(unlocked);
            await ac.connect(alice).deposit(e("1000"), alice);
            await time.increase(DELAY);
            await vault.addReward(reward, e("100"));
            await ac.connect(eve).deposit(e("100000"), eve);
            await ac.autoCompound();
            expect(await ac.assetsOf(alice)).to.be.closeTo(e("1100"), 10n ** 3n);
            expect(await ac.assetsOf(eve)).to.be.closeTo(e("100000"), 10n ** 3n);
        });

        it("one token without liquidity does not block the others", async function () {
            const { vault, ac, reward, router, asset, alice, owner, Token } = await loadFixture(unlocked);
            const dead = await Token.deploy("Dead", "DEAD", 18);
            await dead.mint(owner, e("100"));
            await dead.approve(vault, ethers.MaxUint256);
            await ac.connect(alice).deposit(e("1000"), alice);
            await time.increase(DELAY);
            await vault.addReward(dead, e("10"));
            await vault.addReward(reward, e("10"));
            // A rate this large overflows inside getAmountsOut, i.e. the quote itself reverts
            await router.setExchangeRate(dead, asset, ethers.MaxUint256);

            await expect(ac.autoCompound()).to.emit(ac, "RewardSwapFailed").and.to.emit(ac, "TokenSwapped");
            expect(await ac.totalAssets()).to.equal(e("1010"));
        });

        it("announces both steps of an ownership transfer", async function () {
            const { ac, owner, alice, bob } = await loadFixture(unlocked);
            await expect(ac.transferOwnership(alice))
                .to.emit(ac, "OwnershipTransferStarted")
                .withArgs(owner.address, alice.address);
            await expect(ac.connect(bob).acceptOwnership()).to.be.revertedWithCustomError(ac, "NotOwner");
            await ac.connect(alice).acceptOwnership();
            expect(await ac.owner()).to.equal(alice.address);
        });
    });
});
