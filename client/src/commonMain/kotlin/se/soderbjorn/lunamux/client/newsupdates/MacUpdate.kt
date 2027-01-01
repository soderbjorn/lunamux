/**
 * How far the installation of a new version of the Mac app has got, and the
 * words for it.
 *
 * The work is done by `electron/updates.js` in the Electron main process; the
 * desktop renderer turns each state it sends into a [MacUpdate] and draws it, in
 * News & Updates and in the line at the top of the window. The words are here,
 * and not in the renderer, so that they can be tested.
 *
 * @see NewsUpdatesBackingViewModel
 */
package se.soderbjorn.lunamux.client.newsupdates

import se.soderbjorn.lunamux.client.update.PlatformVersionInfo

/**
 * One state of `electron/updates.js`.
 *
 * @property step what is going on.
 * @property code the build number it is about.
 * @property got how many bytes have come, while [Step.DOWNLOADING].
 * @property size how many there are, while [Step.DOWNLOADING].
 * @property why the reason, with [Step.FAILED]: `network`, `damaged`, `full`,
 *   `refused`, `place` or `server`.
 */
data class MacUpdate(
    val step: Step = Step.NONE,
    val code: Long = 0,
    val got: Long = 0,
    val size: Long = 0,
    val why: String? = null,
) {
    /** The steps, by the lower-case words `updates.js` uses. */
    enum class Step { NONE, DOWNLOADING, READY, RESTARTING, FAILED }

    /** Whether the download is good and only the restart has to be tried again. */
    val restartFailed: Boolean get() = step == Step.FAILED && why == "server"

    /**
     * What the line at the top of the window says.
     *
     * @param version the version there is.
     * @return one or two sentences.
     */
    fun line(version: PlatformVersionInfo): String {
        val name = "Lunamux ${version.latestVersionName}"
        return when (step) {
            Step.NONE -> version.download?.let { "$name is available (${megabytes(it.size)} MB)." } ?: "$name is available."
            Step.DOWNLOADING -> "Downloading $name"
            Step.READY -> "$name is ready to install."
            Step.RESTARTING -> "Restarting…"
            Step.FAILED -> when (why) {
                "damaged" -> "The download was damaged and has been thrown away. Your Lunamux has not changed."
                "full" -> "There is not enough space on this Mac for the download."
                "refused" -> "macOS did not accept the update, so it was not installed. Your Lunamux has not changed."
                "place" -> "Lunamux can't update itself from where it is. Move it to your Applications folder and open it from there."
                "server" -> "The background server did not stop, so the update was not installed. Your terminals are still running."
                else -> "The download did not finish. Your Lunamux has not changed."
            }
        }
    }

    /**
     * What the dialog says under the name of the version.
     *
     * @param version the version there is.
     * @return a few words, or the whole sentence when it failed.
     */
    fun under(version: PlatformVersionInfo): String = when (step) {
        Step.NONE -> version.download?.let { "New version, ${megabytes(it.size)} MB" } ?: "New version"
        Step.DOWNLOADING -> soFar
        Step.READY -> "Downloaded"
        Step.RESTARTING, Step.FAILED -> line(version)
    }

    /** "118 of 241 MB". */
    val soFar: String get() = "${megabytes(got)} of ${megabytes(size)} MB"

    /** How much of the download has come, from 0 to 100. */
    val percent: Int get() = if (size <= 0) 0 else (got * 100 / size).toInt().coerceIn(0, 100)

    companion object {
        /**
         * @param word the `step` of a state from `updates.js`.
         * @return that step; one this build does not know is nothing going on.
         */
        fun step(word: String?): Step = Step.entries.firstOrNull { it.name.lowercase() == word } ?: Step.NONE

        /**
         * What is asked before a restart that would end terminals.
         *
         * @param terminals how many, or a negative number when that is not known.
         * @return the text under "Restart to update?".
         */
        fun askNote(terminals: Int): String = when {
            terminals < 0 -> "What is running in your terminals will stop."
            terminals == 1 -> "A terminal is open. What is running in it will stop."
            else -> "$terminals terminals are open. What is running in them will stop."
        } + " Your layout and scrollback are kept."

        /** As Finder counts them, and never 0 for something. */
        internal fun megabytes(bytes: Long): String =
            if (bytes <= 0) "0" else ((bytes + 500_000) / 1_000_000).coerceAtLeast(1).toString()
    }
}
