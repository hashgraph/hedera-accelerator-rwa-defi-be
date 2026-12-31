import { expect } from "chai";
import { ethers } from "hardhat";
import { loadFixture, time } from "@nomicfoundation/hardhat-network-helpers";

const e = ethers.parseEther;
const CLIFF = 100;
const UNLOCK = 1000;

/** Regression tests for the Halborn findings on BasicVault, AsyncVault and AutoCompounder. */
describe("Audit regressions - V1 vaults and auto-compounder", function () {
    async function base() {
        const [owner, alice, bob, eve] = await ethers.getSigners();
        const Token = await ethers.getContractFactory("MockERC20");
        const asset = await Token.deploy("Asset", "AST", 18);
        const reward = await Token.deploy("USDC", "USDC", 18);
        const fee = { receiver: ethers.ZeroAddress, token: ethers.ZeroAddress, feePercentage: 0 };
        return { owner, alice, bob, eve, Token, asset, reward, fee };
    }

    async function deployWith(name: "BasicVault" | "AsyncVault", cliff = CLIFF, unlock = UNLOCK) {
        const b = await base();
        const Vault = await ethers.getContractFactory(name);
        const vault: any = await Vault.deploy(b.asset, "V", "V", b.fee, b.owner, b.owner, cliff, unlock);
        for (const user of [b.owner, b.alice, b.bob, b.eve]) {
            await b.asset.mint(user, e("1000000"));
            await b.asset.connect(user).approve(vault, ethers.MaxUint256);
        }
        await b.reward.mint(b.owner, e("1000000"));
        await b.reward.approve(vault, ethers.MaxUint256);
        const router = await (await ethers.getContractFactory("MockUniswapV2Router")).deploy();
        await b.asset.mint(router, e("1000000"));
        const ac: any = await (
            await ethers.getContractFactory("AutoCompounder")
        ).deploy(router, vault, b.reward, "AC", "AC", b.owner);
        for (const user of [b.alice, b.bob, b.eve]) await b.asset.connect(user).approve(ac, ethers.MaxUint256);
        return { ...b, vault, router, ac };
    }
    const basic = () => deployWith("BasicVault");
    const asyncVault = () => deployWith("AsyncVault");

    async function stake(vault: any, user: any, amount: bigint, receiver = user) {
        if (vault.interface.getFunction("requestDeposit")) {
            await vault.connect(user).requestDeposit(amount, user, user);
            return vault.connect(user)["deposit(uint256,address)"](amount, receiver);
        }
        return vault.connect(user).deposit(amount, receiver);
    }

    for (const [name, fixture] of [
        ["BasicVault", basic],
        ["AsyncVault", asyncVault],
    ] as const) {
        describe(`${name} rewards`, function () {
            it("credits the receiver of the shares, not the caller", async function () {
                const { vault, reward, alice, bob } = await loadFixture(fixture);
                await stake(vault, alice, e("100"), bob);
                await vault.addReward(reward, e("10"));
                expect(await vault.getUserReward(alice, reward)).to.equal(0);
                expect(await vault.getUserReward(bob, reward)).to.equal(e("10"));
                expect(await vault.lockedOf(bob)).to.equal(e("100"));
                expect(await vault.lockedOf(alice)).to.equal(0);
            });

            it("does not pay past rewards on a top-up", async function () {
                const { vault, reward, alice, bob } = await loadFixture(fixture);
                await stake(vault, alice, e("100"));
                await stake(vault, bob, e("100"));
                await vault.addReward(reward, e("10"));
                await stake(vault, bob, e("900"));
                expect(await vault.getUserReward(bob, reward)).to.equal(e("5"));
                await vault.connect(bob).claimAllReward(0, bob);
                await vault.connect(alice).claimAllReward(0, alice);
                expect(await reward.balanceOf(vault)).to.equal(0);
            });

            it("pays every reward exactly once", async function () {
                const { vault, reward, alice, bob } = await loadFixture(fixture);
                await stake(vault, alice, e("100"));
                await stake(vault, bob, e("100"));
                await vault.addReward(reward, e("10"));
                await time.increase(CLIFF + UNLOCK);

                // Exit half of the position, so that part of the reward is already settled
                if (name === "AsyncVault") await vault.connect(alice).requestRedeem(e("50"), alice, alice);
                await vault.connect(alice).redeem(e("50"), alice, alice);

                await vault.connect(alice).claimExactReward(reward, alice, e("2"));
                await vault.connect(alice).claimAllReward(0, alice);
                await vault.connect(alice).claimAllReward(0, alice);
                expect(await reward.balanceOf(alice)).to.equal(e("5"));
                expect(await vault.getUserReward(alice, reward)).to.equal(0);
                await expect(vault.connect(alice).claimExactReward(reward, alice, 1)).to.be.revertedWith(
                    "HederaVault: Actual reward is less than passed"
                );

                await vault.addReward(reward, e("15"));
                expect(await vault.getUserReward(alice, reward)).to.equal(e("5"));
                expect(await vault.getUserReward(bob, reward)).to.equal(e("15"));
            });

            it("accepts known tokens at the token limit and rejects dust", async function () {
                const { vault, reward, owner, alice, Token } = await loadFixture(fixture);
                await stake(vault, alice, e("100"));
                await vault.addReward(reward, e("1"));
                for (let i = 0; i < 9; i++) {
                    const token = await Token.deploy("R", "R", 18);
                    await token.mint(owner, e("1"));
                    await token.approve(vault, e("1"));
                    await vault.addReward(token, e("1"));
                }
                await vault.addReward(reward, e("1"));
                await expect(vault.addReward(reward, 1)).to.be.reverted;
                const extra = await Token.deploy("R", "R", 18);
                await extra.mint(owner, e("1"));
                await extra.approve(vault, e("1"));
                await expect(vault.addReward(extra, e("1"))).to.be.reverted;
            });
        });

        describe(`${name} lock`, function () {
            it("keeps vested shares withdrawable after a top-up", async function () {
                const { vault, alice } = await loadFixture(fixture);
                await stake(vault, alice, e("100"));
                await time.increase(CLIFF + UNLOCK);
                await stake(vault, alice, e("100"));
                expect(await vault.unlockedOf(alice)).to.equal(e("100"));
                expect(await vault.lockedOf(alice)).to.equal(e("100"));
                await time.increase(CLIFF + UNLOCK);
                expect(await vault.unlockedOf(alice)).to.equal(e("200"));
            });

            it("cannot be extended by somebody else's dust deposits", async function () {
                const { vault, alice, eve } = await loadFixture(fixture);
                await stake(vault, alice, e("100"));
                await time.increase(CLIFF + UNLOCK / 2);
                const before = await vault.unlockedOf(alice);
                for (let i = 0; i < 5; i++) await stake(vault, eve, 1n, alice);
                expect(await vault.unlockedOf(alice)).to.be.greaterThanOrEqual(before);
                await time.increase(UNLOCK / 2);
                expect(await vault.lockedOf(alice)).to.equal(0);
            });

            it("applies a new lock time to new deposits only, within bounds", async function () {
                const { vault, alice, bob } = await loadFixture(fixture);
                await stake(vault, alice, e("100"));
                await vault.setSharesLockTime(100 * UNLOCK);
                await stake(vault, bob, e("100"));
                await time.increase(CLIFF + UNLOCK);
                expect(await vault.lockedOf(alice)).to.equal(0);
                expect(await vault.lockedOf(bob)).to.be.greaterThan(e("98"));
                await expect(vault.setSharesLockTime(366 * 86400)).to.be.revertedWith(`${name}: lock too long`);
                await expect(deployWith(name, CLIFF, 366 * 86400)).to.be.revertedWith(`${name}: lock too long`);
                await expect(deployWith(name, 366 * 86400, UNLOCK)).to.be.revertedWith(`${name}: lock too long`);
            });

            it("still blocks share transfers", async function () {
                const { vault, alice, bob } = await loadFixture(fixture);
                await stake(vault, alice, e("100"));
                await expect(vault.connect(alice).transfer(bob, 1)).to.be.revertedWith(
                    `${name}: transfers disabled`
                );
                await expect(vault.connect(alice).transfer(vault, 1)).to.be.revertedWith(
                    `${name}: transfers disabled`
                );
            });
        });
    }

    describe("BasicVault withdrawals", function () {
        it("books an allowance withdrawal on the owner of the shares", async function () {
            const { vault, asset, reward, alice, bob } = await loadFixture(basic);
            await stake(vault, alice, e("100"));
            await vault.addReward(reward, e("10"));
            await time.increase(CLIFF + UNLOCK);
            await vault.connect(alice).approve(bob, e("60"));
            await vault.connect(bob).withdraw(e("30"), bob, alice);
            await vault.connect(bob).redeem(e("30"), bob, alice);
            expect(await asset.balanceOf(bob)).to.equal(e("1000060"));
            expect(await vault.unlockedOf(alice)).to.equal(e("40"));
            expect(await vault.getUserReward(alice, reward)).to.equal(e("10"));
            await vault.addReward(reward, e("10"));
            expect(await vault.getUserReward(alice, reward)).to.equal(e("20"));
        });
    });

    describe("AsyncVault redemptions", function () {
        it("only lets the owner or an operator request a redemption", async function () {
            const { vault, alice, eve } = await loadFixture(asyncVault);
            await stake(vault, alice, e("100"));
            await time.increase(CLIFF + UNLOCK);
            // Eve's own shares are still locked: naming an unlocked owner must not help her
            await stake(vault, eve, e("100"));
            await expect(vault.connect(eve).requestRedeem(e("100"), eve, alice)).to.be.revertedWithCustomError(
                vault,
                "InvalidController"
            );
            await expect(vault.connect(eve).requestRedeem(e("100"), eve, eve)).to.be.revertedWith(
                "AsyncVault: shares are locked"
            );
            await vault.connect(alice).setOperator(eve, true);
            await vault.connect(eve).requestRedeem(e("100"), alice, alice);
            expect(await vault.balanceOf(alice)).to.equal(0);
            expect(await vault.maxWithdraw(alice)).to.equal(e("100"));
        });

        it("does not pay redeeming holders from unclaimed deposits", async function () {
            const { vault, asset, alice, bob } = await loadFixture(asyncVault);
            await stake(vault, alice, e("100"));
            await time.increase(CLIFF + UNLOCK);
            await vault.connect(bob).requestDeposit(e("100"), bob, bob);
            await vault.connect(alice).requestRedeem(e("100"), alice, alice);
            await vault.connect(alice).redeem(e("100"), alice, alice);
            expect(await asset.balanceOf(alice)).to.equal(e("1000000"));
            await vault.connect(bob)["deposit(uint256,address)"](e("100"), bob);
            expect(await vault.balanceOf(bob)).to.equal(e("100"));
            expect(await vault.totalAssets()).to.equal(e("100"));
        });

        it("distributes new rewards only over shares that are not in escrow", async function () {
            const { vault, reward, alice, bob } = await loadFixture(asyncVault);
            await stake(vault, alice, e("100"));
            await stake(vault, bob, e("100"));
            await time.increase(CLIFF + UNLOCK);
            await vault.connect(alice).requestRedeem(e("100"), alice, alice);
            await vault.addReward(reward, e("10"));
            expect(await vault.getUserReward(alice, reward)).to.equal(0);
            expect(await vault.getUserReward(bob, reward)).to.equal(e("10"));
        });
    });

    describe("AutoCompounder", function () {
        it("does not reinvest rewards that are owed to a holder", async function () {
            const { vault, ac, reward, alice, bob } = await loadFixture(basic);
            await ac.connect(alice).deposit(e("100"), alice);
            await ac.connect(bob).deposit(e("100"), bob);
            await vault.addReward(reward, e("10"));
            await ac.connect(alice).claimExactUserReward(alice);
            await expect(ac.claim()).to.be.revertedWithCustomError(ac, "InsufficientReward");
            expect(await ac.getPendingReward(bob)).to.equal(e("5"));
            await ac.connect(bob).claimExactUserReward(bob);
            expect(await reward.balanceOf(bob)).to.equal(e("5"));
        });

        it("cannot double-spend rewards by transferring aTokens", async function () {
            const { vault, ac, reward, alice, bob } = await loadFixture(basic);
            await ac.connect(alice).deposit(e("100"), alice);
            await vault.addReward(reward, e("10"));
            await ac.connect(alice).claimExactUserReward(alice);
            await ac.connect(alice).transfer(bob, e("100"));
            await ac.connect(bob).claimExactUserReward(bob);
            expect(await reward.balanceOf(bob)).to.equal(0);
        });

        it("prices aTokens by its own vault shares and compounds before new deposits", async function () {
            const { vault, ac, asset, reward, alice, bob, eve } = await loadFixture(basic);
            await stake(vault, eve, e("900"));
            await ac.connect(alice).deposit(e("100"), alice);
            expect(await ac.exchangeRate()).to.equal(e("1"));
            await vault.addReward(reward, e("1000"));
            await ac.connect(bob).deposit(e("200"), bob);
            expect(await ac.balanceOf(bob)).to.equal(e("100"));

            await time.increase(CLIFF + UNLOCK);
            await ac.connect(bob).withdraw(e("100"), bob);
            expect(await asset.balanceOf(bob)).to.equal(e("1000000"));
            await ac.connect(alice).withdraw(e("100"), alice);
            expect(await asset.balanceOf(alice)).to.equal(e("1000100"));
        });

        it("compounds a holder's own rewards without diluting the others", async function () {
            const { vault, ac, reward, alice, bob } = await loadFixture(basic);
            await ac.connect(alice).deposit(e("100"), alice);
            await ac.connect(bob).deposit(e("100"), bob);
            await vault.addReward(reward, e("200"));
            await ac.connect(alice).claimExactUserReward(alice);
            await vault.addReward(reward, e("200"));

            // The second reward doubles both positions, then bob adds the 100 reserved for him
            await ac.connect(bob).compoundUserReward();
            const rate = await ac.exchangeRate();
            expect(((await ac.balanceOf(alice)) * e("1")) / rate).to.equal(e("200"));
            expect(((await ac.balanceOf(bob)) * e("1")) / rate).to.equal(e("300"));
            await expect(ac.connect(bob).compoundUserReward()).to.be.revertedWithCustomError(
                ac,
                "InsufficientReward"
            );
        });

        it("cannot be blocked by dust worth less than one vault share", async function () {
            const { vault, ac, asset, reward, owner, alice, bob } = await loadFixture(asyncVault);
            await ac.connect(alice).deposit(100n, alice);
            await asset.mint(vault, 1000n);
            await reward.transfer(ac, 1n);
            await vault.addReward(reward, 1n);
            await expect(ac.connect(bob).deposit(e("1"), bob)).to.emit(ac, "Deposit");
            expect(owner.address).to.equal(await ac.owner());
        });

        it("has a configurable reward threshold and reports failed swaps", async function () {
            const { vault, ac, router, reward, alice, eve } = await loadFixture(basic);
            await ac.connect(alice).deposit(e("100"), alice);
            await vault.addReward(reward, e("10"));
            await expect(ac.connect(eve).setMinReward(1)).to.be.revertedWithCustomError(
                ac,
                "OwnableUnauthorizedAccount"
            );
            await expect(ac.setMinReward(e("11"))).to.emit(ac, "MinRewardUpdated").withArgs(10_000_000, e("11"));
            await expect(ac.claim()).to.be.revertedWithCustomError(ac, "InsufficientReward");
            await ac.setMinReward(0);
            await expect(ac.claim()).to.emit(ac, "Claim").withArgs(e("10"));

            await vault.addReward(reward, e("10"));
            await router.setShouldFail(true);
            await expect(ac.connect(alice).deposit(e("100"), alice)).to.emit(ac, "RewardSwapFailed");
        });
    });
});
