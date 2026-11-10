package cc.lxy.meteor

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SharedFileNamesTest {
    @Test
    fun keepsAnOrdinaryName() {
        assertEquals("Holiday photo.jpg", safeFileName("Holiday photo.jpg"))
    }

    @Test
    fun aNameCannotLeaveTheShareFolder() {
        assertEquals("_.._etc_passwd", safeFileName("/../etc/passwd"))
        assertEquals("a_b_c.txt", safeFileName("a\\b/c.txt"))
        assertEquals("env", safeFileName("..env"))
        assertEquals("line_break.txt", safeFileName("line\nbreak.txt"))
    }

    @Test
    fun anEmptyNameFallsBack() {
        assertEquals("shared", safeFileName(null))
        assertEquals("shared", safeFileName("  "))
        assertEquals("shared", safeFileName("..."))
    }

    @Test
    fun aLongNameIsShortenedKeepingItsExtension() {
        val name = safeFileName("界".repeat(100) + ".jpeg")

        assertTrue(name.toByteArray().size <= 200)
        assertTrue(name.endsWith("界.jpeg"))
    }

    @Test
    fun aTakenNameIsNumbered() {
        assertEquals("a.png", uniqueFileName("a.png", setOf("b.png")))
        assertEquals("a (2).png", uniqueFileName("a.png", setOf("a.png")))
        assertEquals(
            "a (3).png",
            uniqueFileName("a.png", setOf("a.png", "a (2).png")),
        )
        assertEquals("notes (2)", uniqueFileName("notes", setOf("notes")))
        assertEquals(".env (2)", uniqueFileName(".env", setOf(".env")))
    }
}
