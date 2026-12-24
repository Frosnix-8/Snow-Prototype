extends Node
## Worker threads that evaluate the collision of legacy tiles.
##
## Unified snow uses the engine's WorkerThreadPool instead and never queues anything here.

const MAX_THREADS := 3
var NUM_THREADS := clampi(OS.get_processor_count(), 1, MAX_THREADS)

## Print the number of threads at startup.
@export var debug_print := false

var threads: Array[Thread] = []
## Tiles waiting for a worker, without duplicates. Guarded by [member queue_mutex].
var job_queue: Array[LegacySnowTile] = []
var queue_mutex := Mutex.new()
## Counts the queued jobs and lets idle workers sleep.
var queue_semaphore := Semaphore.new()
var running := true

func _init() -> void:
	for i in NUM_THREADS:
		var thread := Thread.new()
		thread.start(_worker_loop)
		threads.append(thread)
	if debug_print:
		print("[SNOW] Started ", NUM_THREADS, " legacy tile threads.")

## Ask a worker to evaluate the queued stamps of [param tile].
func enqueue_tile(tile: LegacySnowTile) -> void:
	queue_mutex.lock()
	if tile not in job_queue:
		job_queue.append(tile)
	queue_mutex.unlock()
	queue_semaphore.post()

## Body of each worker. Sleeps until a tile is queued.
func _worker_loop() -> void:
	while running:
		queue_semaphore.wait()
		queue_mutex.lock()
		if job_queue.is_empty():
			queue_mutex.unlock()
			continue
		var tile: LegacySnowTile = job_queue.pop_front()
		queue_mutex.unlock()
		if is_instance_valid(tile):
			LegacySnowTile.process_queued_stamps(tile)
		else:
			push_warning("attempted to access invalid tile ", tile)

## Wake and join every worker. Safe to call twice.
func shutdown() -> void:
	if not running:
		return
	running = false
	for i in threads.size():
		queue_semaphore.post()
	for thread in threads:
		thread.wait_to_finish()

func _exit_tree() -> void:
	shutdown()
