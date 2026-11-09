package partial

// ChunkSize is the fixed transfer block size.
const ChunkSize int64 = 4 * 1024 * 1024

// Resume decides where a partial upload continues.
// A partial resumes only when its length equals the confirmed prefix, that
// prefix is a whole number of chunks, and the prefix hash matches.
// A completed file whose full hash matches is ready to finalize even when its
// size is not a multiple of ChunkSize.
func Resume(partialSize, confirmedOffset, total int64, prefixOK bool) (offset int64, restart bool) {
	if total > 0 && partialSize == total && confirmedOffset == total && prefixOK {
		return total, false
	}
	if !prefixOK || partialSize != confirmedOffset || confirmedOffset < 0 {
		return 0, true
	}
	if confirmedOffset%ChunkSize != 0 {
		return 0, true
	}
	return confirmedOffset, false
}
