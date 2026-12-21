"""Bounded checkout and shutdown behavior shared by asynchronous workers."""
import asyncio


async def database_call(pool, function, *args, **kwargs):
    def operation():
        with pool.connection() as connection:
            return function(connection, *args, **kwargs)
    operation_task = asyncio.create_task(asyncio.to_thread(operation))
    try:
        return await asyncio.shield(operation_task)
    except asyncio.CancelledError:
        # A thread cannot be cancelled. Wait for the bounded SQL operation
        # to release its checkout before shutdown closes the pool. A spend
        # reservation committed during cancellation remains conservatively held.
        while not operation_task.done():
            try:
                await asyncio.shield(operation_task)
            except asyncio.CancelledError:
                continue
            except Exception:
                break
        if operation_task.done() and not operation_task.cancelled():
            operation_task.exception()
        raise


async def process_batch(jobs, process, concurrency):
    # Repository validates/fairly bounds claims. Do not silently slice and
    # leave already-leased excess jobs behind if that contract regresses.
    if len(jobs) > concurrency:
        raise ValueError("claim exceeded worker concurrency")
    tasks = [asyncio.create_task(process(job)) for job in jobs]
    try:
        await asyncio.gather(*tasks)
    finally:
        # gather does not cancel siblings when one DB failure escapes. Drain
        # all children before another tick or closing the connection pool.
        for task in tasks:
            if not task.done() and not task.cancelling():
                task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
    return len(jobs)
