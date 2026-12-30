package nl.wiebenieuwenhuis.tender.ui.camera

import androidx.annotation.StringRes
import androidx.compose.animation.core.animateOffsetAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowLeft
import androidx.compose.material.icons.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.ZoomIn
import androidx.compose.material.icons.filled.ZoomOut
import androidx.compose.material.icons.outlined.CenterFocusStrong
import androidx.compose.material.icons.outlined.CenterFocusWeak
import androidx.compose.material.icons.outlined.MyLocation
import androidx.compose.material.icons.outlined.TouchApp
import androidx.compose.material3.AssistChip
import androidx.compose.material3.AssistChipDefaults
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FilterChipDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.rememberVectorPainter
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.key.utf16CodePoint
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.toSize
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import nl.wiebenieuwenhuis.tender.R
import nl.wiebenieuwenhuis.tender.ui.components.Tv
import java.util.Locale
import kotlin.math.abs
import kotlin.math.roundToInt

/** What Frigate can do with a PTZ camera: each runs from its command until STOP, at one speed. */
enum class PtzCommand(val raw: String, @StringRes val title: Int) {
    Up("MOVE_UP", R.string.ptz_move_up),
    Down("MOVE_DOWN", R.string.ptz_move_down),
    Left("MOVE_LEFT", R.string.ptz_move_left),
    Right("MOVE_RIGHT", R.string.ptz_move_right),
    ZoomIn("ZOOM_IN", R.string.ptz_zoom_in),
    ZoomOut("ZOOM_OUT", R.string.ptz_zoom_out),
    FocusIn("FOCUS_IN", R.string.ptz_focus_in),
    FocusOut("FOCUS_OUT", R.string.ptz_focus_out);

    companion object {
        /**
         * The nearest of the four directions for a finger at [x], [y] from the middle of the pad;
         * none in the middle. Near a diagonal the direction that runs goes on, so an unsteady
         * finger does not switch back and forth.
         */
        fun direction(x: Float, y: Float, deadZone: Float, current: PtzCommand?): PtzCommand? {
            if (x * x + y * y <= deadZone * deadZone) return null
            val sideways = when (current) {
                Left, Right -> abs(x) * 1.3f >= abs(y)
                Up, Down -> abs(x) > abs(y) * 1.3f
                else -> abs(x) >= abs(y)
            }
            return if (sideways) { if (x < 0) Left else Right } else { if (y < 0) Up else Down }
        }
    }
}

/**
 * Steers one camera: what it can do, and the command that runs now. [dragZooms]: this Frigate can
 * zoom in on a box drawn on the picture (since 0.18). [send] gives Frigate the payload.
 */
class PtzSteering(private val dragZooms: Boolean = true, private val send: (String) -> Unit) {
    var features by mutableStateOf<List<String>?>(null)
    var presets by mutableStateOf<List<String>>(emptyList())
    var running by mutableStateOf<PtzCommand?>(null)
        private set
    /** The key that started [running]. */
    private var heldKey: Key? = null

    // Unknown capabilities: show everything but focus, which few cameras have.
    val canMove get() = features?.contains("pt") ?: true
    val canZoom get() = features?.contains("zoom") ?: true
    val canFocus get() = features?.contains("focus") ?: false
    /** Frigate has said that the camera pans and tilts: its keys steer without opening PTZ. */
    val isKnownToMove get() = features?.contains("pt") ?: false
    /** The camera can turn to a point in its picture. */
    val canPoint get() = features?.contains("pt-r-fov") ?: false
    /** It can zoom in on a part of its picture as well. */
    val canPointAndZoom get() = canPoint && dragZooms && features?.contains("zoom-r") == true
    /** Taps and drags on the picture steer the camera ([PtzPointer]). */
    var pointing by mutableStateOf(false)

    private fun can(command: PtzCommand) = when (command) {
        PtzCommand.Up, PtzCommand.Down, PtzCommand.Left, PtzCommand.Right -> canMove
        PtzCommand.ZoomIn, PtzCommand.ZoomOut -> canZoom
        PtzCommand.FocusIn, PtzCommand.FocusOut -> canFocus
    }

    /** Runs until [stop]. */
    fun start(command: PtzCommand) {
        if (command == running || !can(command)) return
        if (running != null) send("STOP")
        running = command
        send(command.raw)
    }

    fun stop() {
        heldKey = null
        if (running == null) return
        running = null
        send("STOP")
    }

    /** A short move, for TalkBack, which has no "let go". */
    fun step(command: PtzCommand, scope: CoroutineScope) {
        start(command)
        scope.launch { delay(400); if (running == command) stop() }
    }

    fun goTo(preset: String) {
        stop()
        send("preset_$preset")
    }

    /** Turns the camera so that this point of the picture (0..1 from its top left) is in the middle. */
    fun pointAt(point: Offset) {
        stop()
        send("move_relative_${panTilt(point)}")
    }

    /**
     * Turns the camera to the middle of a box drawn on the picture (0..1), and zooms: a smaller box
     * zooms further. As in Frigate, a box drawn from its top left to its bottom right zooms in, one
     * drawn any other way zooms out.
     */
    fun pointAt(start: Offset, end: Offset) {
        stop()
        // The box in the picture's own shape: as large as its longer side asks for.
        val size = maxOf(abs(end.x - start.x), abs(end.y - start.y)).coerceIn(0.01f, 1f)
        send("move_relative_${panTilt((start + end) / 2f)}_${number(if (zoomsIn(start, end)) size else -size)}")
    }

    /** -1..1 from the middle of the picture, right and up being positive. */
    private fun panTilt(point: Offset) = "${number((point.x - 0.5f) * 2)}_${number((0.5f - point.y) * 2)}"
    private fun number(value: Float) = String.format(Locale.US, "%.4f", value)

    /**
     * The keys of Frigate's web view: the arrows pan and tilt, + and - zoom (with Shift they focus,
     * on a camera that can) and 1 to 9 go to the presets. While PTZ is not [open] (nor
     * switching cameras turned off) the arrows need
     * Ctrl: on their own they go to the other cameras, on every camera, and must not turn one that
     * happens to be next. True when the key was one of these.
     */
    fun onKey(event: KeyEvent, open: Boolean): Boolean {
        // Let go: also when Ctrl went down in the meantime, or the camera would go on moving.
        if (event.type == KeyEventType.KeyUp && heldKey != null && event.key == heldKey) { stop(); return true }
        // Still held, repeating: Ctrl let go first must not turn it into a key for the next camera.
        if (event.type == KeyEventType.KeyDown && event.key == heldKey && event.nativeKeyEvent.repeatCount > 0) return true
        if (event.isAltPressed || event.isMetaPressed) return false
        val arrow = event.key in arrows
        if (if (arrow) !open && !event.isCtrlPressed else event.isCtrlPressed) return false
        val command = command(event)
        val digit = event.utf16CodePoint - '0'.code
        if (event.type == KeyEventType.KeyUp) return command != null || digit in 1..9
        if (event.type != KeyEventType.KeyDown) return false
        if (command != null) {
            if (event.nativeKeyEvent.repeatCount == 0) { start(command); heldKey = event.key }
            return true
        }
        if (digit in 1..9) {
            if (event.nativeKeyEvent.repeatCount == 0) presets.getOrNull(digit - 1)?.let(::goTo)
            return true
        }
        return false
    }

    private fun command(event: KeyEvent): PtzCommand? {
        val focus = event.isShiftPressed && canFocus
        val sign = event.utf16CodePoint.toChar()
        return when {
            event.key == Key.DirectionUp -> PtzCommand.Up
            event.key == Key.DirectionDown -> PtzCommand.Down
            event.key == Key.DirectionLeft -> PtzCommand.Left
            event.key == Key.DirectionRight -> PtzCommand.Right
            // + has a key of its own on one keyboard and is Shift with = on another.
            sign == '+' || sign == '=' -> if (focus) PtzCommand.FocusIn else PtzCommand.ZoomIn
            sign == '-' || sign == '_' -> if (focus) PtzCommand.FocusOut else PtzCommand.ZoomOut
            else -> null
        }
    }

    companion object {
        private val arrows = setOf(Key.DirectionUp, Key.DirectionDown, Key.DirectionLeft, Key.DirectionRight)

        fun zoomsIn(start: Offset, end: Offset) = end.x > start.x && end.y > start.y
    }
}

/**
 * Steering a PTZ camera: a round pad to pan and tilt, zoom, focus and its presets. Shows only what
 * the camera supports (from /api/<camera>/ptz/info). [overlay] is the compact style on the picture.
 */
@Composable
fun PtzControls(steering: PtzSteering, overlay: Boolean = false) {
    val haptics = LocalHapticFeedback.current
    LaunchedEffect(steering.running) { if (steering.running != null) haptics.performHapticFeedback(HapticFeedbackType.SegmentTick) }
    Column(if (overlay) Modifier else Modifier.fillMaxWidth().padding(bottom = 16.dp),
        horizontalAlignment = if (overlay) Alignment.Start else Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(if (overlay) 10.dp else 16.dp)) {
        if (!overlay) Text(stringResource(if (steering.canMove) R.string.pan_tilt_zoom else R.string.zoom), style = MaterialTheme.typography.titleMedium)
        // While pointing, every spot of the picture should be within reach: over it, only what a tap
        // or a drag cannot do stays.
        val clear = overlay && steering.pointing
        if (!clear || (steering.canZoom && !steering.canPointAndZoom)) Row(horizontalArrangement = Arrangement.spacedBy(if (overlay) 14.dp else 28.dp), verticalAlignment = Alignment.CenterVertically) {
            // A remote moves from button to button: on a TV each direction is a button of its own.
            if (steering.canMove && !clear) { if (Tv.isTv) DirectionButtons(steering, overlay) else PtzPad(steering, overlay) }
            if (steering.canZoom) Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                HoldButton(Icons.Filled.ZoomIn, PtzCommand.ZoomIn, steering, overlay)
                HoldButton(Icons.Filled.ZoomOut, PtzCommand.ZoomOut, steering, overlay)
            }
            if (steering.canFocus && !clear) Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                HoldButton(Icons.Outlined.CenterFocusStrong, PtzCommand.FocusIn, steering, overlay)
                HoldButton(Icons.Outlined.CenterFocusWeak, PtzCommand.FocusOut, steering, overlay)
            }
        }
        if (steering.presets.isNotEmpty() && !clear) LazyRow(if (overlay) Modifier.widthIn(max = 320.dp) else Modifier,
            horizontalArrangement = Arrangement.spacedBy(8.dp), contentPadding = PaddingValues(horizontal = if (overlay) 0.dp else 16.dp)) {
            items(steering.presets) { p ->
                AssistChip(onClick = { steering.goTo(p) }, label = { Text(p.replaceFirstChar { it.uppercase() }) },
                    leadingIcon = { Icon(Icons.Outlined.MyLocation, null, Modifier.size(16.dp)) },
                    colors = if (overlay) AssistChipDefaults.assistChipColors(containerColor = Color.Black.copy(alpha = 0.55f),
                        labelColor = Color.White, leadingIconContentColor = Color.White) else AssistChipDefaults.assistChipColors())
            }
        }
        // Not on a TV: there is nothing to point with. Last, so it stays in place when the rest makes room.
        if (steering.canPoint && !Tv.isTv) FilterChip(steering.pointing, { steering.pointing = !steering.pointing },
            label = { Text(stringResource(if (steering.canPointAndZoom) R.string.ptz_tap_to_move_drag_to_zoom else R.string.ptz_tap_to_move)) },
            leadingIcon = { Icon(Icons.Outlined.TouchApp, null, Modifier.size(16.dp)) },
            colors = if (overlay) FilterChipDefaults.filterChipColors(containerColor = Color.Black.copy(alpha = 0.55f),
                labelColor = Color.White, iconColor = Color.White) else FilterChipDefaults.filterChipColors())
    }
}

private val overlayFill = Color.Black.copy(alpha = 0.55f)
private val overlayEdge = Color.White.copy(alpha = 0.15f)

@Composable
private fun tint(steering: PtzSteering, command: PtzCommand, overlay: Boolean) = when {
    steering.running == command -> MaterialTheme.colorScheme.primary
    overlay -> Color.White
    else -> MaterialTheme.colorScheme.onSurface
}

/**
 * A round pad to pan and tilt. The camera moves while it is held, in the direction of the finger
 * from the middle, and changes direction as the finger slides around, without letting go.
 */
@Composable
private fun PtzPad(steering: PtzSteering, overlay: Boolean) {
    val size: Dp = if (overlay) 136.dp else 172.dp
    var finger by remember { mutableStateOf<Offset?>(null) }
    val scope = rememberCoroutineScope()
    val label = stringResource(R.string.ptz_pan_and_tilt)
    val actions = listOf(PtzCommand.Up, PtzCommand.Down, PtzCommand.Left, PtzCommand.Right)
        .map { c -> CustomAccessibilityAction(stringResource(c.title)) { steering.step(c, scope); true } }
    Box(
        Modifier.size(size).clip(CircleShape)
            .background(if (overlay) overlayFill else MaterialTheme.colorScheme.surfaceContainerHigh)
            .border(1.dp, if (overlay) overlayEdge else MaterialTheme.colorScheme.outlineVariant, CircleShape)
            .semantics { contentDescription = label; customActions = actions }
            .pointerInput(steering) {
                val middle = Offset(this.size.width / 2f, this.size.height / 2f)
                val deadZone = this.size.width * 0.13f
                awaitEachGesture {
                    val down = awaitFirstDown()
                    // Also when the system takes the touch away: the camera always stops.
                    try {
                        var change = down
                        while (change.pressed) {
                            change.consume()
                            val at = change.position - middle
                            finger = at
                            val command = PtzCommand.direction(at.x, at.y, deadZone, steering.running)
                            if (command != null) steering.start(command) else steering.stop()
                            change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                        }
                        change.consume()
                    } finally {
                        finger = null
                        steering.stop()
                    }
                }
            },
    ) {
        // The knob follows the finger, up to near the edge, and springs back.
        val target = finger ?: Offset.Zero
        val knob by animateOffsetAsState(target, if (finger == null) spring() else snap(), label = "knob")
        Box(
            Modifier.align(Alignment.Center)
                .offset {
                    val most = size.toPx() * 0.24f
                    val distance = knob.getDistance()
                    val at = if (distance > most) knob * (most / distance) else knob
                    IntOffset(at.x.roundToInt(), at.y.roundToInt())
                }
                .size(size * 0.34f).clip(CircleShape)
                .background((if (overlay) Color.White else MaterialTheme.colorScheme.onSurfaceVariant).copy(alpha = if (finger == null) 0.28f else 0.5f)),
        )
        @Composable fun Arrow(icon: ImageVector, command: PtzCommand, at: Alignment) =
            Icon(icon, null, Modifier.align(at).padding(6.dp).size(26.dp), tint = tint(steering, command, overlay))
        Arrow(Icons.Filled.KeyboardArrowUp, PtzCommand.Up, Alignment.TopCenter)
        Arrow(Icons.Filled.KeyboardArrowDown, PtzCommand.Down, Alignment.BottomCenter)
        Arrow(Icons.Filled.KeyboardArrowLeft, PtzCommand.Left, Alignment.CenterStart)
        Arrow(Icons.Filled.KeyboardArrowRight, PtzCommand.Right, Alignment.CenterEnd)
    }
}

/** TV: four buttons, each held with OK. */
@Composable
private fun DirectionButtons(steering: PtzSteering, overlay: Boolean) {
    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        HoldButton(Icons.Filled.KeyboardArrowUp, PtzCommand.Up, steering, overlay)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            HoldButton(Icons.Filled.KeyboardArrowLeft, PtzCommand.Left, steering, overlay)
            Spacer(Modifier.size(if (overlay) 46.dp else 56.dp))
            HoldButton(Icons.Filled.KeyboardArrowRight, PtzCommand.Right, steering, overlay)
        }
        HoldButton(Icons.Filled.KeyboardArrowDown, PtzCommand.Down, steering, overlay)
    }
}

/** Runs the command while held (a finger, or OK on a remote or keyboard). */
@Composable
private fun HoldButton(icon: ImageVector, command: PtzCommand, steering: PtzSteering, overlay: Boolean) {
    val scope = rememberCoroutineScope()
    val label = stringResource(command.title)
    Box(
        Modifier.size(if (overlay) 46.dp else 56.dp).clip(CircleShape)
            .background(if (overlay) overlayFill else MaterialTheme.colorScheme.surfaceContainerHigh)
            .border(1.dp, if (overlay) overlayEdge else MaterialTheme.colorScheme.outlineVariant, CircleShape)
            .semantics { contentDescription = label; onClick { steering.step(command, scope); true } }
            .onKeyEvent { e ->
                if (e.key != Key.DirectionCenter && e.key != Key.Enter && e.key != Key.NumPadEnter) return@onKeyEvent false
                when (e.type) {
                    KeyEventType.KeyDown -> if (e.nativeKeyEvent.repeatCount == 0) steering.start(command)
                    KeyEventType.KeyUp -> steering.stop()
                }
                true
            }
            .focusable()
            .pointerInput(command, steering) {
                awaitEachGesture {
                    awaitFirstDown().consume()
                    steering.start(command)
                    try { waitForUpOrCancellation() } finally { steering.stop() }
                }
            },
        contentAlignment = Alignment.Center,
    ) { Icon(icon, null, tint = tint(steering, command, overlay)) }
}

/**
 * Over the picture while "Tap to move" is on, as in Frigate's web view: a tap turns the camera so
 * that the tapped spot comes in the middle; a box drawn from top left to bottom right zooms in on
 * what is in it, and one drawn the other way zooms out. The picture, of this [aspect], is fitted in
 * this box, with black bars around it.
 */
@Composable
fun PtzPointer(steering: PtzSteering, aspect: Float, modifier: Modifier = Modifier) {
    var drag by remember { mutableStateOf<Pair<Offset, Offset>?>(null) }
    // Shows for a moment where the camera is going: it takes a while to get there.
    var target by remember { mutableStateOf<Offset?>(null) }
    val haptics = LocalHapticFeedback.current
    LaunchedEffect(target) { if (target != null) { delay(900); target = null } }
    val color = MaterialTheme.colorScheme.primary
    val zoomIn = rememberVectorPainter(Icons.Filled.ZoomIn)
    val zoomOut = rememberVectorPainter(Icons.Filled.ZoomOut)
    Box(modifier
        .pointerInput(steering, aspect) {
            // Less than this is a tap, as in Frigate.
            val dragDistance = 15.dp.toPx()
            fun isDrag(a: Offset, b: Offset) = abs(a.x - b.x) >= dragDistance || abs(a.y - b.y) >= dragDistance
            awaitEachGesture {
                val down = awaitFirstDown()
                val picture = pictureRect(size.toSize(), aspect)
                if (picture.isEmpty) return@awaitEachGesture
                val start = down.position
                var end = start
                var released = false
                try {
                    var change = down
                    while (true) {
                        change.consume()
                        end = change.position
                        if (!change.pressed) { released = true; break }
                        drag = if (steering.canPointAndZoom && isDrag(start, end)) start.within(picture) to end.within(picture) else null
                        change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                    }
                } finally { drag = null }
                if (!released) return@awaitEachGesture
                val from = start.within(picture)
                val to = end.within(picture)
                if (steering.canPointAndZoom && isDrag(start, end)) {
                    steering.pointAt(from.unit(picture), to.unit(picture))
                    target = (from + to) / 2f
                } else {
                    // On a black bar there is nothing to go to.
                    if (!picture.contains(end)) return@awaitEachGesture
                    steering.pointAt(to.unit(picture))
                    target = to
                }
                haptics.performHapticFeedback(HapticFeedbackType.SegmentTick)
            }
        }
        .drawBehind {
            val line = Stroke(2.dp.toPx())
            drag?.let { (a, b) ->
                val at = Offset(minOf(a.x, b.x), minOf(a.y, b.y))
                val box = Size(abs(b.x - a.x), abs(b.y - a.y))
                drawRect(color, at, box, alpha = 0.15f)
                drawRect(color, at, box, style = line)
                // Which way it goes, as that depends on how the box is drawn.
                val icon = 24.dp.toPx()
                translate(at.x + (box.width - icon) / 2, at.y + (box.height - icon) / 2) {
                    with(if (PtzSteering.zoomsIn(a, b)) zoomIn else zoomOut) { draw(Size(icon, icon), colorFilter = ColorFilter.tint(Color.White)) }
                }
            }
            target?.let {
                drawCircle(color, 18.dp.toPx(), it, style = line)
                drawCircle(color, 3.dp.toPx(), it)
            }
        })
}

private fun pictureRect(size: Size, aspect: Float): Rect {
    if (size.isEmpty() || aspect <= 0f) return Rect.Zero
    val width = minOf(size.width, size.height * aspect)
    val height = width / aspect
    return Rect(Offset((size.width - width) / 2, (size.height - height) / 2), Size(width, height))
}

private fun Offset.within(r: Rect) = Offset(x.coerceIn(r.left, r.right), y.coerceIn(r.top, r.bottom))
private fun Offset.unit(r: Rect) = Offset((x - r.left) / r.width, (y - r.top) / r.height)
