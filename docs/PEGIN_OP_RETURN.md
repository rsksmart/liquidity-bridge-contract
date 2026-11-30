# Peg-in OP_RETURN

This document records the layout of the OP_RETURN output that a BTC deposit can carry to ask for a contract call, and how `BtcTransactionReader` reads it. The SDK builds this output and the LPS parses it, so both must follow this layout.

An OP_RETURN output is a Bitcoin output whose script starts with `0x6a`. It can never be spent, so it only carries data.

The user must sign the deposit with `SIGHASH_ALL`, the default in wallets. Then the signature covers every output, so nobody can change the OP_RETURN after the user signs. Other signature types do not give this guarantee: `SIGHASH_NONE` covers no output, and `SIGHASH_SINGLE` covers only the output at the same index as the input. The SDK must build the deposit with `SIGHASH_ALL`.

## Layout

The OP_RETURN pushes one payload:

| Offset | Size | Field          | Value                                         |
| ------ | ---- | -------------- | --------------------------------------------- |
| 0      | 1    | `magic`        | `0xF0`                                        |
| 1      | 1    | `version`      | `1`                                           |
| 2      | 20   | `destContract` | The RSK address to call; not the zero address |
| 22     | 4    | `maxGasLimit`  | `uint32`, big-endian: the gas for the call    |
| 26     | any  | `callData`     | The data for the call; can be empty           |

The fixed part is 26 bytes (`BtcTransactionReader.FLYOVER_CALL_DATA_OFFSET`). With only an address and no call data, the payload is exactly 26 bytes.

Example script for a 26-byte payload: `6a 1a f0 01 <20-byte destContract> <4-byte maxGasLimit>`. Here `0x1a` is the push opcode: "26 bytes follow".

## Rules

1. **Only the first OP_RETURN output is read.** It can be at any position in the transaction, because the user's wallet chooses the output order. Any later OP_RETURN output is ignored.
2. **The script must be OP_RETURN followed by exactly one push.** The push is either a direct push (`0x01`–`0x4b`, where the opcode is the data length) or `OP_PUSHDATA1` (`0x4c` followed by a 1-byte length). The pushed length must end exactly at the end of the script. Any other script is `BadPush`: a bare OP_RETURN, `OP_0`, `OP_PUSHDATA2`, `OP_PUSHDATA4`, a second push, or a wrong length. So the payload is at most 255 bytes, and `callData` at most 229 bytes.
3. **The payload must have a valid header.** `BtcTransactionReader.readFlyoverOpReturn` checks, in this order, and returns the first fault:

   | Fault             | When                                 |
   | ----------------- | ------------------------------------ |
   | `BadPush`         | Rule 2 fails                         |
   | `TooShort`        | The payload is shorter than 26 bytes |
   | `WrongMagic`      | The first byte is not `0xF0`         |
   | `WrongVersion`    | The second byte is not `1`           |
   | `ZeroDestination` | `destContract` is the zero address   |

4. **Any first OP_RETURN counts as a Flyover OP_RETURN.** An OP_RETURN from another protocol, such as the bridge's own `RSKT` format, usually returns `WrongMagic`.
5. **The reader does not check the range of `maxGasLimit`.** The allowed range is a contract rule, so `PegInContract` checks it.

## Why the first OP_RETURN, and not a fixed position

Peg-out reads its OP_RETURN at a fixed position (output 1), because the LP builds that transaction itself. A peg-in deposit is built by the user's wallet, which decides the output order. Some wallets sort outputs (BIP69), so the position can change between transactions. Reading the first OP_RETURN, wherever it is, works with any wallet.

## Why the push opcode is checked

In a Bitcoin script, a push opcode states how many bytes follow. `BtcUtils.parseNullDataScript` removes only the `0x6a` byte, so the push opcode would be read as the first payload byte, and every valid payload would fail the magic check. The reader strips the push opcode first and accepts only the two push forms a payload of up to 255 bytes needs.

## The contract call

`requestPegIn` checks the payload with the deposit rules, then makes the call. Without an OP_RETURN, the LP pays `rskAddr` with 2,300 gas, and the user pays for the gas by the same rule as for a call (rule 3).

1. **`maxGasLimit` must be greater than 0 and at most `PegInConfiguration.maxCallGas`.** Otherwise `requestPegIn` reverts with `CallGasOutOfRange`. `maxCallGas = 0` turns contract calls off.
2. **The call gets `maxGasLimit` gas.** The LP cannot change it. When the call sends value, Rootstock adds a 2,300-gas stipend on top. If the LP's transaction has too little gas left to forward all of it, `requestPegIn` reverts with `InsufficientCallGas`, and the LP can retry with more gas.
3. **The user pays `gasFee = (requestGas + maxGasLimit + 2300) * gasPrice`.** `requestGas` is the gas of `requestPegIn` itself (see [Why the gas is measured](#why-the-gas-is-measured)). The 2,300 is the stipend. The gas forwarded to the destination is charged, not the gas it used, because the value sent must be fixed before the call. `gasPrice` is `tx.gasprice`, capped at `block.basefee * (10,000 + maxGasPriceAboveBaseFee) / 10,000`. The LP can pay a higher gas price, but the user pays at most the cap. If `gasFee` is more than `min(amount, maxAmount) - pegInFee`, `requestPegIn` reverts with `GasFeeTooHigh`.
4. **The LP fronts exactly what the destination receives: `netToUser = min(amount, maxAmount) - pegInFee - gasFee`.** The LPS gets `netToUser` from a simulation of its transaction: a wrong `msg.value` reverts with `IncorrectFronting(expected, actual)`. `msg.value` must be exact, so the LPS keeps `tx.gasprice` below the cap, with a margin: then `gasPrice` is `tx.gasprice`, and the simulation gives the value the mined transaction needs. Settlement repays the LP `netToUser`, `pegInFee` and `gasFee`.
5. **If the call fails, the LP keeps all it fronted.** The claim is marked failed, and settlement repays the LP only `pegInFee` and `gasFee`. The rest of the release goes to `rskAddr`, the refund address.
6. **An unclaimed deposit makes no call.** `resolvePegIn` pays `rskAddr`.

## Why `msg.value` must be exact

`requestPegIn` only fronts the user's money. It returns nothing to the LP, except the whole `msg.value` when the destination refuses the payment. Every repayment to the LP happens in `resolvePegIn`.

Above the cap, `gasFee` depends on the `block.basefee` of the block that includes the transaction. The LP cannot know that value when it signs. Accepting a `msg.value` above `netToUser` would fix this, but the claim would then have to store the excess until `resolvePegIn` returns it. Instead, the LPS keeps `tx.gasprice` below the cap. An LP that bids above the cap to win a race accepts that a base-fee change before inclusion makes `requestPegIn` revert with `IncorrectFronting`.

## Why the gas is measured

The LP pays the gas of `requestPegIn`, and the user repays it through `gasFee`. The gas grows with the deposit transaction: in the tests, about 380,000 gas for a normal deposit and 6,400,000 for a 3,000-byte one. A fixed charge would make small deposits pay too much or large deposits too little, and LPs must claim deposits of up to 3,000 bytes or be slashed.

`requestPegIn` measures its gas with `gasleft()`, which measures only the gas the code uses. Before any code runs, Rootstock charges 21,000 per transaction and 16 gas per non-zero calldata byte, so `requestPegIn` adds 16 gas per byte of `btcTxSerialized` and `_FIXED_REQUEST_GAS`. `_FIXED_REQUEST_GAS` holds the 21,000, the rest of the calldata, which has a fixed size, and the parts of `requestPegIn` outside the measurement. The fee does not count `msg.data.length`: the ABI decoder ignores bytes after the arguments, so an LP could add zero bytes that cost it 4 gas each and charge the user 16. Rootstock prices gas by fixed rules, with no lower price for an account or slot used before in the transaction, so the same input and state use the same gas. The simulation of rule 4 therefore gives the same `gasFee` as the mined transaction.

The bridge confirmations call is the exception. It costs 315 more gas for each new BTC block, so a block between the simulation and inclusion would change `gasFee` and make the claim revert. `requestPegIn` charges the confirmations check as a fixed 66,000 gas inside `_FIXED_REQUEST_GAS`, which covers a depth of 100 blocks. An LP that claims a deeper deposit pays the difference.

`_FIXED_REQUEST_GAS` is measured in the tests. A Rootstock upgrade that changes gas prices needs a new measurement and a contract upgrade.

## Why `maxGasLimit` has limits

- **0 is rejected.** With "0 means no cap", the call would get all the gas left in the LP's transaction. The LP sets that gas limit, and the user pays for all gas forwarded, so the LP would choose the user's fee.
- **`maxCallGas` is the maximum.** A deposit that asks for more gas than an LP can send cannot be claimed. The deposit rules reject it, so its unclaimed settlement does not slash LPs. Without the maximum, one such deposit could slash all peg-in LPs.

The maximum protects LPs; the call still gets the gas the user signed. Governance must keep `maxCallGas` well below the Rootstock block gas limit, and `(maxCallGas + 2300 + 6,400,000)` times the gas price cap below `minAmount` minus its fee. 6,400,000 is about the `requestGas` of a 3,000-byte deposit in the tests.

## Why an invalid OP_RETURN is not slashable

A deposit whose first OP_RETURN is invalid, or asks for gas outside `1..maxCallGas`, fails the deposit rules. LPs cannot claim it, so `resolvePegIn` does not slash them for it. The deposit still settles, and `rskAddr` gets the release.
