@tool
extends RefCounted
## Spreads the work on many rows of snow over all cores of the processor. The snow of a map has some hundred thousand
## heights, and one core alone would stop the picture for a third of a second when a match starts.
##
## The result is the same as on one core, value for value, so every peer still gets identical snow.[br]
## Inside a loop over many places, do not read properties of other objects. All cores then wait for each other. Read
## them into variables before the loop.

## Fewer values than this are worked out by the caller. Handing them out would take longer than the work.
const WORTH_SPREADING := 4000
## Pieces for each core. More than one evens out rows that take longer than others.
const PIECES_PER_CORE := 2

# ============ MAIN: work out all rows ============

## Work out [param rows] rows of [param width] values and return them one after the other. [param work] gets the first row
## and the one after the last, and returns the values of these rows. It must not change anything that others read.
static func gather(rows: int, width: int, work: Callable) -> PackedFloat32Array:
	if rows * width < WORTH_SPREADING or not _may_spread():
		return work.call(0, rows)
	var count := mini(OS.get_processor_count() * PIECES_PER_CORE, rows)
	var pieces: Array[PackedFloat32Array] = []
	pieces.resize(count)
	_spread(count, func(piece: int) -> void:
		pieces[piece] = work.call(rows * piece / count, rows * (piece + 1) / count))
	var result := PackedFloat32Array()
	for piece in pieces:
		result.append_array(piece)
	return result

# ============ MAIN: do separate jobs ============

## Call [param job] with every number below [param count] and wait for all. The jobs run at the same time, so each may
## only change what belongs to it.
static func each(count: int, job: Callable) -> void:
	if count > 1 and _may_spread():
		_spread(count, job)
		return
	for i in count:
		job.call(i)

## A worker that waits for other workers could wait forever, so only the main thread hands out work.
static func _may_spread() -> bool:
	return OS.get_thread_caller_id() == OS.get_main_thread_id()

static func _spread(count: int, job: Callable) -> void:
	WorkerThreadPool.wait_for_group_task_completion(WorkerThreadPool.add_group_task(job, count, -1, true, "Snow rows"))
