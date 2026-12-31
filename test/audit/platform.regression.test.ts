import { expect, ethers, upgrades } from "../setup";
import {
    loadFixture,
    time,
    mine,
    impersonateAccount,
    setBalance,
} from "@nomicfoundation/hardhat-network-helpers";

const e = ethers.parseEther;
const usd = (n: string) => ethers.parseUnits(n, 6);

/** Regression tests for the Halborn findings on the exchange, treasury, governance and upkeeper. */
describe("Audit regressions - platform", function () {
    describe("OneSidedExchange", function () {
        async function fixture() {
            const [owner, user] = await ethers.getSigners();
            const exchange = await ethers.deployContract("OneSidedExchange");
            const deployToken = async (decimals: number) => {
                const token = await ethers.deployContract("ERC20Mock", ["T", "T", decimals]);
                await token.mint(owner.address, ethers.parseUnits("1000", decimals));
                await token.mint(user.address, ethers.parseUnits("1000", decimals));
                await token.approve(exchange, ethers.MaxUint256);
                await token.connect(user).approve(exchange, ethers.MaxUint256);
                return token;
            };
            const a18 = await deployToken(18);
            const b18 = await deployToken(18);
            const c6 = await deployToken(6);
            const end = (await time.latest()) + 3600;
            for (const token of [a18, b18, c6]) {
                await exchange.deposit(token, ethers.parseUnits("500", await token.decimals()));
            }
            await exchange.setSellPrice(a18, 10, end);
            await exchange.setBuyPrice(b18, 5, end);
            return { owner, user, exchange, a18, b18, c6, end };
        }

        it("swaps 1 A (price 10) for 2 B (price 5)", async function () {
            const { exchange, user, a18, b18 } = await loadFixture(fixture);
            expect(await exchange.estimateTokenReturns(a18, b18, e("1"))).to.deep.equal([e("1"), e("2")]);
            await exchange.connect(user).swap(a18, b18, e("1"));
            expect(await a18.balanceOf(user)).to.equal(e("999"));
            expect(await b18.balanceOf(user)).to.equal(e("1002"));
        });

        it("converts between decimals in both directions without losing precision", async function () {
            const { exchange, a18, c6, end } = await loadFixture(fixture);
            await exchange.setBuyPrice(c6, 3, end);
            expect((await exchange.estimateTokenReturns(a18, c6, e("1")))[1]).to.equal(3333333n);
            await exchange.setSellPrice(c6, 1, end);
            await exchange.setBuyPrice(a18, 3, end);
            expect((await exchange.estimateTokenReturns(c6, a18, usd("1")))[1]).to.equal(333333333333333333n);
        });

        it("does not take tokens for nothing", async function () {
            const { exchange, user, a18, c6, end } = await loadFixture(fixture);
            await exchange.setBuyPrice(c6, 5, end);
            await expect(exchange.connect(user).swap(a18, c6, 1)).to.be.revertedWithCustomError(
                exchange,
                "InvalidAmount",
            );
        });

        it("accepts prices until their end time and not after it", async function () {
            const { exchange, user, a18, b18, end } = await loadFixture(fixture);
            await exchange.connect(user).swap(a18, b18, e("1"));
            await time.increaseTo(end);
            await expect(exchange.connect(user).swap(a18, b18, e("1"))).to.be.revertedWithCustomError(
                exchange,
                "NoPriceExists",
            );
            await expect(exchange.setSellPrice(a18, 1, end)).to.be.revertedWith("Interval must be in the future");
            await expect(exchange.setBuyPrice(a18, 1, end)).to.be.revertedWith("Interval must be in the future");
        });

        it("counts limits from the moment they are set", async function () {
            const { exchange, user, a18, b18, end } = await loadFixture(fixture);
            await exchange.connect(user).swap(a18, b18, e("5"));
            await exchange.setThreshold(a18, 5, 1000, end);
            await exchange.connect(user).swap(a18, b18, e("5"));
            await expect(exchange.connect(user).swap(a18, b18, 1)).to.be.revertedWithCustomError(
                exchange,
                "InvalidAmount",
            );
        });
    });

    describe("Treasury and governance", function () {
        const fixture = () => deployGovernance("ERC20Mock", ["Building", "BLD", 18]);
        const blockVotesFixture = () => deployGovernance("ERC20BlockVotesMock", []);

        async function deployGovernance(tokenContract: string, tokenArgs: any[]) {
            const [owner, alice, bob, eve, safe1, safe2] = await ethers.getSigners();
            const usdc = await ethers.deployContract("ERC20Mock", ["USDC", "USDC", 6]);
            const token = (await ethers.deployContract(tokenContract, tokenArgs)) as any;
            const other = await ethers.deployContract("ERC20Mock", ["Other", "OTH", 18]);
            const proxy = async (name: string, args: any[]) => {
                const factory = await ethers.getContractFactory(name);
                const beacon = await upgrades.deployBeacon(factory);
                return (await upgrades.deployBeaconProxy(beacon, factory, args)) as any;
            };
            const treasury = await proxy("Treasury", [
                await usdc.getAddress(),
                usd("1000"),
                2000,
                owner.address,
                owner.address,
                owner.address,
            ]);
            const registry = await ethers.deployContract("AuditRegistry", [owner.address]);
            const governance = await proxy("BuildingGovernance", [
                await token.getAddress(),
                "Governance",
                owner.address,
                await treasury.getAddress(),
                await registry.getAddress(),
            ]);
            await treasury.grantGovernanceRole(governance);

            const fee = { receiver: ethers.ZeroAddress, token: ethers.ZeroAddress, feePercentage: 0 };
            const vault = await ethers.deployContract("BasicVault", [
                await token.getAddress(),
                "V",
                "V",
                fee,
                await treasury.getAddress(),
                owner.address,
                0,
                0,
            ]);
            await treasury.addVault(vault);

            // The threshold is 1% of 1000 tokens
            await token.mint(alice.address, e("990"));
            await token.mint(bob.address, e("10"));
            await token.connect(alice).delegate(alice.address);

            const governanceAddress = await governance.getAddress();
            await impersonateAccount(governanceAddress);
            await setBalance(governanceAddress, e("1"));
            const dao = await ethers.getSigner(governanceAddress);
            return { owner, alice, bob, eve, safe1, safe2, usdc, token, other, treasury, governance, vault, dao };
        }

        it("requires 1% of the supply in votes for every kind of proposal", async function () {
            const { governance, token, bob, eve, safe1, dao } = await loadFixture(fixture);
            expect(await governance.proposalThreshold()).to.equal(e("10"));
            await governance.connect(dao).setSafeAddress(safe1.address);

            await token.connect(bob).delegate(bob.address);
            await governance.connect(bob).createTextProposal(0, "exactly 1%");
            await token.connect(bob).transfer(eve.address, 1);

            for (const call of [
                () => governance.connect(bob).createTextProposal(0, "spam"),
                () => governance.connect(bob).createPaymentProposal(usd("1"), bob.address, "multisig spam"),
                () => governance.connect(bob).createPaymentProposal(usd("1000"), bob.address, "dao spam"),
                () => governance.connect(eve).propose([eve.address], [0], ["0x"], "raw spam"),
            ]) {
                await expect(call()).to.be.revertedWithCustomError(governance, "GovernorInsufficientProposerVotes");
            }
        });

        it("counts votes of a token that uses block numbers", async function () {
            const { governance, treasury, usdc, token, alice, bob, eve } = await loadFixture(blockVotesFixture);
            await usdc.mint(treasury, usd("5000"));
            const id = await governance.connect(alice).createPaymentProposal.staticCall(usd("900"), eve.address, "pay");
            await governance.connect(alice).createPaymentProposal(usd("900"), eve.address, "pay");

            // Votes that were bought after the proposal don't count
            await token.connect(alice).transfer(bob.address, e("400"));
            await token.connect(bob).delegate(bob.address);

            await time.increase(61);
            await governance.connect(alice).castVote(id, 1);
            await governance.connect(bob).castVote(id, 0);
            const votes = await governance.proposalVotes(id);
            expect(votes.forVotes).to.equal(e("990"));
            expect(votes.againstVotes).to.equal(0);
            expect(await governance.quorum(await governance.proposalSnapshot(id))).to.equal(e("10"));

            await time.increase(3601);
            await governance.executePaymentProposal(id);
            expect(await usdc.balanceOf(eve.address)).to.equal(usd("900"));
        });

        it("respects the proposer suffix of a description", async function () {
            const { governance, alice, bob } = await loadFixture(fixture);
            await expect(
                governance.connect(alice).createTextProposal(0, `mine #proposer=${bob.address.toLowerCase()}`),
            ).to.be.revertedWithCustomError(governance, "GovernorRestrictedProposer");
        });

        it("moves the treasury access when the Safe is replaced", async function () {
            const { governance, treasury, safe1, safe2, dao } = await loadFixture(fixture);
            const role = await treasury.GOVERNANCE_ROLE();
            await governance.connect(dao).setSafeAddress(safe1.address);
            await governance.connect(dao).setSafeAddress(safe1.address);
            expect(await treasury.hasRole(role, safe1.address)).to.equal(true);
            await governance.connect(dao).setSafeAddress(safe2.address);
            expect(await treasury.hasRole(role, safe1.address)).to.equal(false);
            expect(await treasury.hasRole(role, safe2.address)).to.equal(true);
            await governance.connect(dao).setSafeAddress(ethers.ZeroAddress);
            expect(await treasury.hasRole(role, safe2.address)).to.equal(false);
        });

        it("lets a vote distribute another reward token to the vault", async function () {
            const { governance, treasury, vault, token, other, usdc, alice, eve } = await loadFixture(fixture);
            await token.connect(alice).approve(vault, e("100"));
            await vault.connect(alice).deposit(e("100"), alice.address);
            await other.mint(await treasury.getAddress(), e("50"));

            await expect(treasury.connect(eve).addVaultReward(other, 1)).to.be.revertedWithCustomError(
                treasury,
                "AccessControlUnauthorizedAccount",
            );
            await expect(treasury.addVaultReward(usdc, 1)).to.be.revertedWith(
                "Treasury: USDC is forwarded automatically",
            );

            const call = treasury.interface.encodeFunctionData("addVaultReward", [await other.getAddress(), e("50")]);
            const args = [[await treasury.getAddress()], [0], [call]];
            await governance.connect(alice).propose(...args, "reward");
            const id = await governance.hashProposal(...args, ethers.id("reward"));
            await time.increase(61);
            await governance.connect(alice).castVote(id, 1);
            await time.increase(3601);
            await mine();
            await governance.execute(...args, ethers.id("reward"));

            expect(await vault.getUserReward(alice.address, other)).to.equal(e("50"));
        });
    });

    describe("UpKeeper", function () {
        it("needs data for every task and paginates without overflow", async function () {
            const upkeeper = await ethers.deployContract("UpKeeper");
            const target = await ethers.deployContract("MockKeeperTarget");
            await upkeeper.registerTask(target, ethers.id("mockFunction()").slice(0, 10));
            await upkeeper.registerTask(target, ethers.id("mockFunctionRevert()").slice(0, 10));
            for (const data of [["0x"], ["0x", "0x", "0x"]]) {
                await expect(upkeeper.executeTasksWithArgs(data)).to.be.revertedWith("UpKeeper: data length mismatch");
            }
            await expect(upkeeper.executeTasksWithArgs(["0x", "0x"])).to.emit(upkeeper, "TaskExecutionSkipped");
            expect(await upkeeper.getTaskListPaginated(1, ethers.MaxUint256)).to.have.length(1);
        });
    });
});
