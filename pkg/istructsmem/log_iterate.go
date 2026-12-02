/*
 * Copyright (c) 2021-present Sigma-Soft, Ltd.
 * @author: Nikolay Nikitin
 */

package istructsmem

import (
	"encoding/binary"
	"fmt"
	"math"

	"github.com/voedger/voedger/pkg/istructs"
)

// MaxPLogBlock is the largest zero-based PLog storage block number.
const MaxPLogBlock = math.MaxUint64 >> partitionBits

// PLogBlockRange is an inclusive range of offsets in one PLog storage block.
type PLogBlockRange struct {
	block       uint64
	first, last uint16
}

// MaxPLogBlock is the highest block number representable by a PLog offset.
const MaxPLogBlock = math.MaxUint64 >> partitionBits

// NewPLogBlockRange selects all valid offsets in a zero-based block.
func NewPLogBlockRange(block uint64) (PLogBlockRange, error) {
	if block > MaxPLogBlock {
		return PLogBlockRange{}, fmt.Errorf("PLog block %d exceeds the offset range", block)
	}
	r := PLogBlockRange{block: block, last: lowMask}
	if block == 0 {
		r.first = uint16(istructs.FirstOffset)
	}
	return r, nil
}

// Offsets returns the starting offset and count to pass to ReadPLog.
func (r PLogBlockRange) Offsets() (first istructs.Offset, count int) {
	return glueLogOffset(r.block, r.first), int(r.last-r.first) + 1
}

// StorageBounds returns the partition key and half-open clustering bounds for IAppStorage.Read.
func (r PLogBlockRange) StorageBounds(partition istructs.PartitionID) (pKey, startCCols, finishCCols []byte) {
	pKey, startCCols = PLogEventKey(partition, glueLogOffset(r.block, r.first))
	if r.last < lowMask {
		finishCCols = uint16bytes(r.last + 1)
	}
	return pKey, startCCols, finishCCols
}

// RowOffset reconstructs the absolute offset from a storage row's clustering column.
func (r PLogBlockRange) RowOffset(cCols []byte) (istructs.Offset, error) {
	if len(cCols) != uint16len {
		return 0, fmt.Errorf("%w: PLog clustering column has length %d", ErrCorruptedData, len(cCols))
	}
	low := binary.BigEndian.Uint16(cCols)
	if low < r.first || low > r.last {
		return 0, fmt.Errorf("%w: PLog clustering value %d outside [%d, %d]", ErrCorruptedData, low, r.first, r.last)
	}
	return glueLogOffset(r.block, low), nil
}

// Function type to read log part (≤ 4096 events). Must read all records offsets within closed range [ofsHi+ofsLo1 … ofsHi+ofsLo2]
//
// Must return ok and nil error to read next part
type logReadPartFuncType func(ofsHi uint64, ofsLo1, ofsLo2 uint16) (ok bool, err error)

// readLogParts in a loop reads events from the log by parts (≤ 4096 events) by call readPart() function
func readLogParts(startOffset istructs.Offset, toReadCount int, readPart logReadPartFuncType) error {
	if toReadCount <= 0 {
		return nil
	}

	var finishOffset istructs.Offset
	if toReadCount == istructs.ReadToTheEnd {
		finishOffset = istructs.Offset(istructs.ReadToTheEnd)
	} else {
		finishOffset = startOffset + istructs.Offset(toReadCount) - 1
	}

	minPart, _ := crackLogOffset(startOffset)
	maxPart, _ := crackLogOffset(finishOffset)

	for part := minPart; part <= maxPart; part++ {
		ccolsFrom := uint16(0)
		if part == minPart {
			_, ccolsFrom = crackLogOffset(startOffset)
		}
		ccolsTo := lowMask
		if (part == maxPart) && (toReadCount != istructs.ReadToTheEnd) && (finishOffset%partitionRecordCount != 0) {
			_, ccolsTo = crackLogOffset(finishOffset)
		}

		ok, err := readPart(part, ccolsFrom, ccolsTo)

		if err != nil {
			return err
		}
		if !ok {
			break
		}
	}

	return nil
}
