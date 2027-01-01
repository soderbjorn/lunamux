/**
 * Test of what `GET /admin/status` tells the desktop app, which decides by it
 * whether to ask before a restart and whether the server is its own.
 */
package se.soderbjorn.lunamux

import kotlin.test.Test
import kotlin.test.assertEquals

/** @see adminStatusJson */
class AdminStatusTest {
    @Test
    fun saysHowManyTerminalsAndWhichBuildStartedIt() {
        assertEquals("""{"terminals":3,"build":"16"}""", adminStatusJson(3, "16"))
        assertEquals("""{"terminals":0,"build":null}""", adminStatusJson(0, null))
        assertEquals("""{"terminals":0,"build":null}""", adminStatusJson(0, "1\"6"))
    }
}
