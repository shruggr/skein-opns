// Makes the two transactions of this folder, once: a mint of the name `sa` from the mine `s` (output 1 of the
// mainnet mint 935e2a47…, ../opns), paid to a TEST KEY published here, and its funding from nowhere. The
// proof of work (22 bits) and the covenant's unlock are real, so the chain's check runs its scripts.
// Never broadcast: the mine it spends was spent on mainnet long ago.
//
//   cp src/fixtures/handles/mint.ts <1sat-name>/frontend/ && bun <1sat-name>/frontend/mint.ts src/fixtures
//   (run from a copy there: its node_modules hold @1sat/templates and @bsv/sdk)
import { createHash, randomBytes } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'
import { OpNS } from '@1sat/templates'
import { P2PKH, PrivateKey, Spend, Transaction, UnlockingScript } from '@bsv/sdk'

const dir = process.argv[2]
const MINE = '935e2a477bda8709874c548fda2d504d490891ccfa5f8443705a8b6a3f403fda'
const key = PrivateKey.fromHex('11'.repeat(32))
const lock = new P2PKH().lock(key.toPublicKey().toAddress())
const source = Transaction.fromHex(readFileSync(`${dir}/opns/${MINE}.hex`, 'utf8').trim())
const node = OpNS.decode(source.outputs[1].lockingScript)
if (!node) throw new Error('output 1 is no mine')

const funding = new Transaction()
funding.addInput({ sourceTXID: '01'.repeat(32), sourceOutputIndex: 0, unlockingScript: UnlockingScript.fromHex('51'), sequence: 0xffffffff })
funding.addOutput({ lockingScript: lock, satoshis: 10000 })

const char = 'a'.charCodeAt(0)
const sha = (b: Uint8Array) => createHash('sha256').update(b).digest()
const work = Buffer.concat([Buffer.from(node.pow), Buffer.from([char]), randomBytes(32)])
let hash: Buffer
for (let n = 0; ; n++) {
	work.writeUInt32LE(n, 33)
	hash = sha(sha(work))
	if (hash[31] === 0 && hash[30] === 0 && (hash[29] & 0xfc) === 0) break
}
const nonce = [...work.subarray(33)]

const tx = new Transaction()
tx.addInput({ sourceTransaction: source, sourceOutputIndex: 1, unlockingScriptTemplate: OpNS.unlock(char, nonce, lock), sequence: 0xffffffff })
tx.addInput({ sourceTransaction: funding, sourceOutputIndex: 0, unlockingScriptTemplate: new P2PKH().unlock(key), sequence: 0xffffffff })
tx.addOutput({ lockingScript: OpNS.lock(OpNS.claimBit(node.claimed, char), node.domain, [...hash]), satoshis: 1 })
tx.addOutput({ lockingScript: OpNS.lock([0], `${node.domain}a`, [...hash]), satoshis: 1 })
tx.addOutput({ lockingScript: OpNS.buildInscription(`${node.domain}a`, lock), satoshis: 1 })
await tx.sign()
for (const [i, input] of tx.inputs.entries()) {
	const from = input.sourceTransaction!.outputs[input.sourceOutputIndex]
	const ok = new Spend({
		sourceTXID: input.sourceTransaction!.id('hex'), sourceOutputIndex: input.sourceOutputIndex, sourceSatoshis: from.satoshis!,
		lockingScript: from.lockingScript, transactionVersion: tx.version, otherInputs: tx.inputs.filter((_, j) => j !== i), outputs: tx.outputs,
		unlockingScript: input.unlockingScript!, inputSequence: input.sequence!, inputIndex: i, lockTime: tx.lockTime,
	}).validate()
	if (!ok) throw new Error(`input ${i} does not verify`)
}
for (const t of [funding, tx]) writeFileSync(`${dir}/handles/${t.id('hex')}.hex`, `${t.toHex()}\n`)
console.log('funding', funding.id('hex'), '\nmint   ', tx.id('hex'))
