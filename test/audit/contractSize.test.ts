import { expect } from "chai";
import { artifacts } from "hardhat";

const MAX_CONTRACT_SIZE = 24576; // EIP-170, also enforced by Hedera

/** The hardhat network allows unlimited sizes, so oversized contracts would only fail on deployment. */
describe("Contract size", function () {
    it("keeps every deployable contract within 24 KB", async function () {
        const oversized: string[] = [];
        for (const name of await artifacts.getAllFullyQualifiedNames()) {
            if (!name.startsWith("contracts/") || /mock/i.test(name)) continue;
            const { deployedBytecode } = await artifacts.readArtifact(name);
            const size = (deployedBytecode.length - 2) / 2;
            if (size > MAX_CONTRACT_SIZE) oversized.push(`${name}: ${size}`);
        }
        expect(oversized).to.deep.equal([]);
    });
});
