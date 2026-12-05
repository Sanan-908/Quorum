import { expect } from "chai";
import { createHash } from "node:crypto";
import { network } from "hardhat";

const { ethers, networkHelpers } = await network.create();

// Juror reasons: optional by default, required when the owner turns it on,
// hidden (hash only) until resolve(), then published by each juror.

const sha = (text: string) => "0x" + createHash("sha256").update(text).digest("hex");

describe("JuryEscrow juror reasons", function () {
  async function disputed({ required }: { required: boolean }) {
    const [owner, client, freelancer, juror1, juror2, juror3, outsider] = await ethers.getSigners();
    const escrow = await ethers.deployContract("JuryEscrow", [60, 120], owner);
    await escrow.waitForDeployment();
    if (required) await escrow.connect(owner).setReasonsRequired(true);

    const stake = ethers.parseEther("0.02");
    for (const j of [juror1, juror2, juror3]) await escrow.connect(j).joinJurors({ value: stake });

    const amount = ethers.parseEther("0.02");
    await escrow.connect(client).createJob(freelancer.address, [amount], 86400, "Reasons Test", { value: amount });
    await escrow.connect(freelancer).submit(0);
    await escrow.connect(client).dispute(0, { value: ethers.parseEther("0.01") });

    const d = await escrow.getDispute(0, client.address);
    const byAddr = new Map([juror1, juror2, juror3].map((s) => [s.address.toLowerCase(), s]));
    const jurors = d.jurors.map((a: string) => byAddr.get(a.toLowerCase())!);
    const disputeId = await escrow.currentDisputeId(0);
    return { escrow, owner, client, outsider, jurors, disputeId };
  }

  async function finish(escrow: any) {
    await networkHelpers.time.increase(121);
    await escrow.resolve(0);
  }

  it("is off by default: a plain vote still works", async function () {
    const { escrow, jurors } = await disputed({ required: false });
    expect(await escrow.reasonsRequired()).to.equal(false);
    await escrow.connect(jurors[0]).vote(0, false);
  });

  it("accepts an optional reason hash and emits ReasonCommitted", async function () {
    const { escrow, jurors, disputeId } = await disputed({ required: false });
    const h = sha("read the delivery link, the files were empty");
    await expect(escrow.connect(jurors[0]).voteWithReason(0, false, h))
      .to.emit(escrow, "ReasonCommitted")
      .withArgs(0n, disputeId, jurors[0].address, h);
    const r = await escrow.getReasons(disputeId);
    expect(r.hashes[0]).to.equal(h);
    expect(r.resolved).to.equal(false);
  });

  it("when required, a vote without a reason is refused", async function () {
    const { escrow, jurors } = await disputed({ required: true });
    await expect(escrow.connect(jurors[0]).vote(0, true)).to.be.revertedWithCustomError(escrow, "ReasonRequired");
    await expect(escrow.connect(jurors[0]).voteWithReason(0, true, ethers.ZeroHash)).to.be.revertedWithCustomError(escrow, "BadInput");
    await escrow.connect(jurors[0]).voteWithReason(0, true, sha("milestone matched the brief"));
  });

  it("keeps the rule a dispute opened with, even if the owner changes it mid-vote", async function () {
    const { escrow, owner, jurors, disputeId } = await disputed({ required: true });
    await escrow.connect(owner).setReasonsRequired(false);
    await expect(escrow.connect(jurors[0]).vote(0, true)).to.be.revertedWithCustomError(escrow, "ReasonRequired");
    expect((await escrow.getReasons(disputeId)).required).to.equal(true);
  });

  it("only the owner can change the setting", async function () {
    const { escrow, outsider } = await disputed({ required: false });
    await expect(escrow.connect(outsider).setReasonsRequired(true)).to.be.revertedWithCustomError(escrow, "NotAllowed");
  });

  it("reasons can be published only after resolution, only by a juror who committed one", async function () {
    const { escrow, jurors, outsider, disputeId } = await disputed({ required: false });
    const h = sha("client never sent the assets the brief required");
    await escrow.connect(jurors[0]).voteWithReason(0, true, h);
    await escrow.connect(jurors[1]).vote(0, true); // no reason

    await expect(escrow.connect(jurors[0]).publishReason(disputeId, "QmCid")).to.be.revertedWithCustomError(escrow, "BadState");
    await finish(escrow);

    await expect(escrow.connect(jurors[1]).publishReason(disputeId, "QmCid")).to.be.revertedWithCustomError(escrow, "NotAllowed");
    await expect(escrow.connect(outsider).publishReason(disputeId, "QmCid")).to.be.revertedWithCustomError(escrow, "NotAllowed");
    await expect(escrow.connect(jurors[0]).publishReason(disputeId, "")).to.be.revertedWithCustomError(escrow, "BadInput");

    const cid = "QmcuHT1y1KV1TcXEgmX39UpKskD7SwPxBh9hYH3wjn13xD";
    await expect(escrow.connect(jurors[0]).publishReason(disputeId, cid))
      .to.emit(escrow, "ReasonPublished")
      .withArgs(disputeId, jurors[0].address, h, cid);
    const r = await escrow.getReasons(disputeId);
    expect(r.resolved).to.equal(true);
    expect(r.cids[0]).to.equal(cid);
    expect(r.cids[1]).to.equal("");
  });

  it("resolution pays out exactly as before when reasons are used", async function () {
    const { escrow, client, jurors } = await disputed({ required: true });
    await escrow.connect(jurors[0]).voteWithReason(0, false, sha("a"));
    await escrow.connect(jurors[1]).voteWithReason(0, false, sha("b"));
    const before = await escrow.balance(client.address);
    await finish(escrow);
    expect(await escrow.balance(client.address)).to.equal(before + ethers.parseEther("0.02"));
  });
});
