import { expect } from "chai";
import { ethers } from "hardhat";
import { loadFixture, time } from "@nomicfoundation/hardhat-network-helpers";

const e = ethers.parseEther;

/** Regression tests for the Halborn findings on Slice and SliceV2. */
describe("Audit regressions - slices", function () {
    async function deploy(name: "Slice" | "SliceV2") {
        const [owner, alice, eve] = await ethers.getSigners();
        const Token = await ethers.getContractFactory("MockERC20");
        const base = await Token.deploy("USDC", "USDC", 18);
        const factory = await ethers.deployContract("UniswapV2Factory", [owner.address]);
        const router = await ethers.deployContract("UniswapV2Router02", [
            await factory.getAddress(),
            await (await ethers.deployContract("WETH9")).getAddress(),
        ]);
        const slice: any = await (
            await ethers.getContractFactory(name)
        ).deploy(router, base, "Slice", "SLC", "ipfs://metadata");

        await base.mint(owner, e("10000000"));
        await base.approve(router, ethers.MaxUint256);

        const position = async (withPool = true) => {
            const asset = await Token.deploy("Asset", "AST", 18);
            const vault = await (
                await ethers.getContractFactory("RewardsVault4626")
            ).deploy(asset, "Vault", "VLT", 18, 0, owner);
            const aToken: any = await (
                await ethers.getContractFactory("RewardsVaultAutoCompounder")
            ).deploy(vault, "AC", "AC", 1, router, base, 300);
            const feed: any = await (await ethers.getContractFactory("MockV3Aggregator")).deploy(18, e("1"));
            for (const user of [owner, alice]) {
                await asset.mint(user, e("10000000"));
                await asset.connect(user).approve(slice, ethers.MaxUint256);
            }
            if (withPool) {
                await asset.approve(router, ethers.MaxUint256);
                await router.addLiquidity(base, asset, e("1000000"), e("1000000"), 0, 0, owner, ethers.MaxUint256);
            }
            return { asset, vault, aToken, feed };
        };
        return { owner, alice, eve, base, router, slice, position };
    }

    async function v1() {
        const c = await deploy("Slice");
        return { ...c, a: await c.position(), b: await c.position() };
    }
    async function v2() {
        const c = await deploy("SliceV2");
        return { ...c, a: await c.position(), b: await c.position(), noPool: await c.position(false) };
    }

    for (const [name, fixture] of [
        ["Slice", v1],
        ["SliceV2", v2],
    ] as const) {
        describe(name, function () {
            it("only lets the owner manage allocations, up to 100% in total", async function () {
                const { slice, eve, a, b } = (await loadFixture(fixture as any)) as any;
                await expect(slice.connect(eve).addAllocation(a.aToken, a.feed, 1)).to.be.revertedWithCustomError(
                    slice,
                    "OwnableUnauthorizedAccount",
                );
                await slice.addAllocation(a.aToken, a.feed, 4000);
                await slice.addAllocation(b.aToken, b.feed, 6000);
                await expect(
                    slice.connect(eve).setAllocationPercentage(a.aToken, 1),
                ).to.be.revertedWithCustomError(slice, "OwnableUnauthorizedAccount");
                await expect(slice.setAllocationPercentage(a.aToken, 4001)).to.be.revertedWith(
                    "Slice: Total allocation exceeds 100%",
                );
                await expect(slice.setAllocationPercentage(a.aToken, 10001)).to.be.revertedWith(
                    "Slice: Invalid percentage",
                );
            });

            it("pays exactly the proportional share, including idle base token", async function () {
                const { slice, base, owner, alice, a } = (await loadFixture(fixture as any)) as any;
                await slice.addAllocation(a.aToken, a.feed, 4000);
                await slice.deposit(a.aToken, e("300"));
                await slice.connect(alice).deposit(a.aToken, e("100"));
                await base.transfer(slice, e("40"));

                await slice.connect(alice).withdraw(e("50"));
                expect(await a.aToken.balanceOf(alice)).to.equal(e("50"));
                expect(await base.balanceOf(alice)).to.equal(e("5"));

                await slice.connect(alice).withdraw(e("50"));
                await slice.connect(owner).withdraw(e("300"));
                expect(await a.aToken.balanceOf(alice)).to.equal(e("100"));
                expect(await a.aToken.balanceOf(owner)).to.equal(e("300"));
                expect(await base.balanceOf(alice)).to.equal(e("10"));
                expect(await base.balanceOf(slice)).to.equal(0);
            });

            it("rejects stale prices", async function () {
                const { slice, a } = (await loadFixture(fixture as any)) as any;
                await slice.addAllocation(a.aToken, a.feed, 4000);
                await slice.deposit(a.aToken, e("100"));
                expect(await slice.getChainlinkDataFeedLatestAnswer(a.asset)).to.equal(e("1"));
                await time.increase(3 * 3600 + 1);
                await expect(slice.getChainlinkDataFeedLatestAnswer(a.asset)).to.be.revertedWith("Slice: Stale price");
                await expect(slice.rebalance()).to.be.revertedWith("Slice: Stale price");
            });

            it("rebalances towards the targets", async function () {
                const { slice, a, b } = (await loadFixture(fixture as any)) as any;
                await slice.addAllocation(a.aToken, a.feed, 5000);
                await slice.addAllocation(b.aToken, b.feed, 5000);
                await slice.deposit(a.aToken, e("300"));
                await slice.deposit(b.aToken, e("100"));
                await time.increase(10);
                await slice.rebalance();
                expect(await a.aToken.balanceOf(slice)).to.be.closeTo(e("200"), e("2"));
                expect(await b.aToken.balanceOf(slice)).to.be.closeTo(e("200"), e("2"));
            });
        });
    }

    describe("SliceV2 removal and configuration", function () {
        it("does not strand a funded position", async function () {
            const { slice, base, owner, alice, eve, a } = await loadFixture(v2);
            const remove = slice["removeAllocation(address)"];
            const liquidate = slice["removeAllocation(address,uint256)"];
            await slice.addAllocation(a.aToken, a.feed, 4000);
            await slice.connect(alice).deposit(a.aToken, e("100"));
            await time.increase(10);

            await expect(remove(a.aToken)).to.be.revertedWith("Slice: Allocation still funded");
            await expect(
                slice.connect(eve)["removeAllocation(address,uint256)"](a.aToken, 0),
            ).to.be.revertedWithCustomError(slice, "OwnableUnauthorizedAccount");
            await expect(liquidate(a.aToken, e("100"))).to.be.revertedWith(
                "Slice: Insufficient base token received",
            );
            await expect(liquidate(a.aToken, e("99"))).to.emit(slice, "AllocationLiquidated");
            expect(await slice.allocations()).to.have.length(0);

            await slice.connect(alice).withdraw(e("100"));
            expect(await base.balanceOf(alice)).to.be.greaterThan(e("99"));

            // The slot and the percentage are free again
            await slice.addAllocation(a.aToken, a.feed, 9999);
            await remove(a.aToken);
            await expect(remove(a.aToken)).to.be.revertedWithCustomError(slice, "AllocationNotFound");
            expect(owner.address).to.equal(await slice.owner());
        });

        it("keeps assets invested when they cannot be sold", async function () {
            const { slice, a, noPool } = await loadFixture(v2);
            await slice.addAllocation(noPool.aToken, noPool.feed, 5000);
            await slice.addAllocation(a.aToken, a.feed, 5000);
            await slice.deposit(noPool.aToken, e("300"));
            await slice.deposit(a.aToken, e("100"));
            await time.increase(10);
            await expect(slice.rebalance()).to.emit(slice, "SwapFailed");
            expect(await noPool.asset.balanceOf(slice)).to.equal(0);
            expect(await noPool.aToken.balanceOf(slice)).to.equal(e("300"));
        });

        it("has bounded, owner-only settings", async function () {
            const { slice, eve, a, b } = await loadFixture(v2);
            await expect(slice.connect(eve).setMaxTokensAmount(1)).to.be.revertedWithCustomError(
                slice,
                "OwnableUnauthorizedAccount",
            );
            await expect(slice.connect(eve).setPriceFreshness(1)).to.be.revertedWithCustomError(
                slice,
                "OwnableUnauthorizedAccount",
            );
            await expect(slice.setMaxTokensAmount(1)).to.emit(slice, "MaxTokensAmountUpdated").withArgs(10, 1);
            await slice.addAllocation(a.aToken, a.feed, 4000);
            await expect(slice.addAllocation(b.aToken, b.feed, 4000)).to.be.revertedWith(
                "Slice: Allocations limit reached",
            );
            await expect(slice.setMaxTokensAmount(51)).to.be.revertedWith("Slice: Limit too high");
            await expect(slice.setMaxTokensAmount(0)).to.be.reverted;
            await expect(slice.setPriceFreshness(2 * 86400 + 1)).to.be.revertedWith("Slice: Invalid price freshness");
            await slice.setPriceFreshness(86400);
            await time.increase(4 * 3600);
            expect(await slice.getChainlinkDataFeedLatestAnswer(a.asset)).to.equal(e("1"));
        });
    });
});
