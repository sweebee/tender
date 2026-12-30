package nl.wiebenieuwenhuis.tender.ui.camera

import androidx.compose.ui.geometry.Offset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PtzSteeringTest {
    private val sent = mutableListOf<String>()
    private val steering = PtzSteering { sent += it }

    @Test fun stopsBeforeAnotherDirection() {
        steering.start(PtzCommand.Left)
        steering.start(PtzCommand.Left)
        steering.start(PtzCommand.Up)
        steering.stop()
        steering.stop()
        assertEquals(listOf("MOVE_LEFT", "STOP", "MOVE_UP", "STOP"), sent)
    }

    @Test fun onlyWhatTheCameraCan() {
        steering.start(PtzCommand.FocusIn)
        steering.features = listOf("zoom")
        steering.start(PtzCommand.Left)
        assertEquals(emptyList<String>(), sent)
        steering.start(PtzCommand.ZoomIn)
        steering.goTo("front door")
        assertEquals(listOf("ZOOM_IN", "STOP", "preset_front door"), sent)
    }

    @Test fun nearestDirection() {
        fun at(x: Float, y: Float, current: PtzCommand? = null) = PtzCommand.direction(x, y, 10f, current)
        assertNull(at(5f, -5f, PtzCommand.Up))
        assertEquals(PtzCommand.Right, at(50f, 20f))
        assertEquals(PtzCommand.Left, at(-50f, 20f))
        assertEquals(PtzCommand.Up, at(20f, -50f))
        assertEquals(PtzCommand.Down, at(20f, 50f))
        // Near the diagonal the direction that runs goes on.
        assertEquals(PtzCommand.Right, at(50f, 55f, PtzCommand.Right))
        assertEquals(PtzCommand.Down, at(55f, 50f, PtzCommand.Down))
        assertEquals(PtzCommand.Down, at(50f, 80f, PtzCommand.Right))
    }

    @Test fun pointsAtASpot() {
        steering.start(PtzCommand.Left)
        steering.pointAt(Offset(0.5f, 0.5f))
        steering.pointAt(Offset(0.75f, 0.25f))
        steering.pointAt(Offset(0f, 1f))
        assertEquals(listOf("MOVE_LEFT", "STOP", "move_relative_0.0000_0.0000", "move_relative_0.5000_0.5000",
            "move_relative_-1.0000_-1.0000"), sent)
    }

    @Test fun zoomsOnABox() {
        // Drawn from top left to bottom right: in. The longer side counts.
        steering.pointAt(Offset(0.5f, 0.25f), Offset(0.75f, 0.35f))
        // Any other way: out.
        steering.pointAt(Offset(0.75f, 0.35f), Offset(0.5f, 0.25f))
        steering.pointAt(Offset(0.5f, 0.35f), Offset(0.75f, 0.25f))
        assertEquals(listOf("move_relative_0.2500_0.4000_0.2500", "move_relative_0.2500_0.4000_-0.2500",
            "move_relative_0.2500_0.4000_-0.2500"), sent)
    }

    @Test fun pointsOnlyWhereTheCameraCan() {
        assertFalse(steering.isKnownToMove || steering.canPoint || steering.canPointAndZoom)
        steering.features = listOf("pt", "zoom", "pt-r-fov")
        assertTrue(steering.isKnownToMove && steering.canPoint)
        assertFalse(steering.canPointAndZoom)
        steering.features = listOf("pt", "zoom", "pt-r-fov", "zoom-r")
        assertTrue(steering.canPointAndZoom)
        // Frigate before 0.18.
        val older = PtzSteering(dragZooms = false) { }
        older.features = steering.features
        assertTrue(older.canPoint)
        assertFalse(older.canPointAndZoom)
    }
}
