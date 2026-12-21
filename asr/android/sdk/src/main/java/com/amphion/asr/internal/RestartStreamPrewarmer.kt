package com.amphion.asr.internal

/**
 * 句间硬重启用的预热流：提前在后台准备好一条已预热的新流，重启时直接换上。
 *
 * 硬重启后 decoder 线程原本要同步预热新流（喂 800 ms 静音并解完，真机约 0.4~0.5 s），这段时间
 * 后续 PCM 只能排队。机主模式下非机主每被拒一句就硬重启一次，积压会越滚越大。这里把同一套预热
 * 挪到后台提前做：[build] 与同步路径调用同一个预热函数、同样的热词和时长，换上的流内部状态与
 * 同步预热出的流相同，识别结果不变。
 *
 * 没有可用的预热流（尚在准备、热词已变、准备失败、已关闭）时 [take] 返回 null，调用方走原同步路径。
 *
 * 线程：[prepare]/[take] 由 decoder 线程调用；[build] 只在 [post] 提交的后台线程上执行。
 * [close] 之后不再启动新的准备；准备中途关闭的流在后台线程上释放，热词已变的旧流在 [take] 的调用线程上释放。
 */
internal class RestartStreamPrewarmer<S : Any>(
    private val post: (Runnable) -> Unit,
    private val build: (hotwords: String) -> S?,
    private val release: (S) -> Unit,
) {
    private val lock = Any()
    private var ready: S? = null
    private var readyHotwords: String? = null
    private var pending = false
    private var closed = false

    /** 没有预热流且不在准备中时，按 [hotwords] 在后台准备一条。 */
    fun prepare(hotwords: String) {
        synchronized(lock) {
            if (closed || pending || ready != null) return
            pending = true
        }
        post(Runnable { buildOne(hotwords) })
    }

    /**
     * 取走热词与 [hotwords] 一致的预热流；没有则返回 null。热词已变的旧流在调用线程上直接释放
     * （不再投到后台：会话关闭后后台线程可能已退出，投递会丢失）。
     */
    fun take(hotwords: String): S? {
        val stale: S
        synchronized(lock) {
            val s = ready ?: return null
            ready = null
            val matches = readyHotwords == hotwords
            readyHotwords = null
            if (matches) return s
            stale = s
        }
        release(stale)
        return null
    }

    /** 关闭：不再准备；手上的预热流在后台线程上释放。调用方随后结束后台线程。 */
    fun close() {
        val leftover: S?
        synchronized(lock) {
            closed = true
            leftover = ready
            ready = null
            readyHotwords = null
        }
        if (leftover != null) post(Runnable { release(leftover) })
    }

    private fun buildOne(hotwords: String) {
        val built = if (isClosed()) null else build(hotwords)
        var discard: S? = null
        synchronized(lock) {
            pending = false
            if (built == null) return
            if (closed || ready != null) {
                discard = built
            } else {
                ready = built
                readyHotwords = hotwords
            }
        }
        discard?.let(release)
    }

    private fun isClosed(): Boolean = synchronized(lock) { closed }
}
