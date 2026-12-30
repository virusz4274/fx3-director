"""One Blackmagic Remote Camera session per process. Private JSON lines over pipes."""
import asyncio
import base64
from fractions import Fraction
import ipaddress
import json
import logging
import os
from pathlib import Path
import signal
import sys
import time
from uuid import UUID

import av
from google.protobuf.message import DecodeError

sys.path.insert(0, str(Path(__file__).resolve().parent / "vendor"))
from cineremote import proto_msgs as pm
from cineremote.session import CameraSession, SessionError
from cineremote.signaling import AuthError


class Problem(Exception):
    """Only these locally authored messages may be returned to the app."""


LOCAL = tuple(map(ipaddress.IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16")))
ISO_STEPS = (50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000,
             1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800)
READ = (18, 20, 6, 19, 5, 22, 3, 4, 7, 8, 10, 12, 27, 33)
FIELDS = {pm.PROPERTY_FIELD[number]: number for number in READ}
PASSIVE = {"hello_request", "heart_beat_request", "heart_beat_response", "disconnect_event",
           "read_property_request", "start_preview_request", "webrtc_sdp_response"}
LINK_ERROR = "Phone connection lost. Check recording on the phone before reconnecting."
STALE_VIDEO = "Phone preview stalled. Check the phone and reconnect."
JPEG_LIMIT = 3 * 1024 * 1024 - 1024  # Leave headroom for JSON after base64 encoding.


def phone_id(info):
    """Only expose a nonzero UUID from an already paired session."""
    raw = info.get("uuid") if isinstance(info, dict) else None
    if not isinstance(raw, str) or len(raw) not in (32, 36):
        return None
    try:
        ident = UUID(raw)
    except ValueError:
        return None
    # UUID() alone also accepts misplaced hyphens and other non-hex characters.
    if ident.int and raw.lower() in (str(ident), ident.hex):
        return str(ident)
    return None


def stoppable(state):
    return state.is_recording or state.is_recording_paused


def busy(state):
    return stoppable(state) or state.is_writing_to_storage


def control_value(prop):
    """Ignore running timecodes and live Auto ISO when comparing overlapping samples."""
    field = prop.WhichOneof("value")
    value = getattr(prop, field)
    if field == "recording_state":
        return value.is_recording, value.is_recording_paused, value.is_writing_to_storage
    if field == "cam_sensibility" and value.metering_mode == 1:
        return "Auto"
    return value


def iso_menu(props):
    """Bind the setting to its lens, range and mode, ignoring live Auto ISO fluctuations."""
    lens = props.get("active_cam")
    bounds = props.get("cam_sensibility_range")
    iso = props.get("cam_sensibility")
    if not iso:
        return None, "", []
    value = {1: "Auto", 2: str(iso.sensibility_iso), 3: "Locked"}.get(iso.metering_mode, "")
    if (not lens or not lens.camera_id or not bounds or
            bounds.camera_id and bounds.camera_id != lens.camera_id or
            not (0 < bounds.sensibility_iso_min <= bounds.sensibility_iso_max) or
            iso.metering_mode not in (1, 2) or value == "0"):
        return None, value, []
    low, high = bounds.sensibility_iso_min, bounds.sensibility_iso_max
    steps = [str(n) for n in ISO_STEPS if low <= n <= high]
    return (lens.camera_id, low, high, value), value, ["Auto", *steps]


def readings(props, editable):
    """Map typed camera data to app rows. Never forward raw phone metadata."""
    rows = []

    def add(key, title, value, choices=()):
        if value:
            rows.append(dict(id=key, title=title, value=value, choices=list(choices)))

    _, iso, choices = iso_menu(props)
    add("iso", "ISO", iso, choices if editable else ())
    if iso == "Auto" and (actual := props["cam_sensibility"].sensibility_iso):
        add("liveISO", "Current ISO", str(actual))
    if (a := props.get("cam_aperture")) and 0 < a.aperture < 100:
        add("aperture", "Aperture", f"f/{a.aperture:.3g}")
    if s := props.get("cam_shutter"):
        speed = s.shutter_speed
        if speed.num and speed.den:
            add("shutter", "Shutter", f"{speed.num}/{speed.den} s")
        elif 0 < s.shutter_angle <= 360:
            add("shutter", "Shutter", f"{s.shutter_angle:g}°")
        elif s.metering_mode == 1:
            add("shutter", "Shutter", "Auto")
    if wb := props.get("cam_white_balance"):
        add("whiteBalance", "White balance", {1: "Auto", 2: "Kelvin", 3: "Locked"}.get(wb.metering_mode))
        if wb.white_balance_kelvin:
            add("kelvin", "Temperature", f"{wb.white_balance_kelvin} K")
    if f := props.get("cam_focus"):
        add("focus", "Focus mode", "Locked" if f.is_locked else "AF" if f.is_auto else "MF")
    if (active := props.get("active_cam")) and (lenses := props.get("available_cams")):
        lens = next((c.lens for c in lenses.cameras if c.id == active.camera_id), None)
        if lens and lens.focal_length_mm:
            facing = "Front" if lens.type in (4, 7) else "Rear" if lens.type in (1, 2, 3, 5, 6) else ""
            add("lens", "Lens", f"{facing} {lens.focal_length_mm} mm".strip())
    if (fmt := props.get("recording_format")) and fmt.width and fmt.height:
        rate = props.get("cam_framerate")
        fps = rate.playback_frame_rate if rate else None
        suffix = f" · {fps.num / fps.den:.5g} fps" if fps and fps.num and fps.den else ""
        add("format", "Format", f"{fmt.width} × {fmt.height}{suffix}")
    if (battery := props.get("battery")) and 0 <= battery.available_percentage <= 1:
        add("battery", "Battery", f"{battery.available_percentage:.0%}")
    if (media := props.get("active_storage")) and media.HasField("storage_device"):
        hours, seconds = divmod(media.storage_device.runtime_secs, 3600)
        add("remaining", "Time remaining", f"{hours:02}:{seconds // 60:02}:{seconds % 60:02}")
    return rows


class Frames:
    """Keep at most one unconsumed image. Duplicate timestamps never refresh its age."""

    def __init__(self):
        self.enabled = False
        self.first = asyncio.Event()
        self.latest = self.pts = self.encoder = None
        self.stamp = self.count = 0

    def enable(self, enabled):
        self.enabled = enabled
        self.latest = None
        self.first.clear()
        self.stamp = time.monotonic()

    def receive(self, frame):
        if (not self.enabled or frame.pts is None or frame.is_corrupt or
                self.pts is not None and frame.pts <= self.pts):
            return
        self.latest, self.pts, self.stamp = frame, frame.pts, time.monotonic()
        self.first.set()

    def encode(self, frame):
        scale = min(1, 1280 / max(frame.width, frame.height))
        w, h = (max(2, int(x * scale / 2) * 2) for x in (frame.width, frame.height))
        if self.encoder is None or (w, h) != (self.encoder.width, self.encoder.height):
            codec = av.CodecContext.create("mjpeg", "w")
            codec.width, codec.height, codec.pix_fmt = w, h, "yuvj420p"
            codec.time_base = Fraction(1, 60)
            codec.flags |= av.codec.context.Flags.qscale
            codec.global_quality = 4 * 118
            self.encoder = codec
        image = frame.reformat(width=w, height=h, format=self.encoder.pix_fmt)
        image.pts, image.time_base, image.pict_type = self.count, self.encoder.time_base, 0
        self.count += 1
        packet = self.encoder.encode(image)[0]
        if packet.size >= JPEG_LIMIT:
            raise Problem("Preview too large.")
        return base64.b64encode(packet).decode("ascii")

    async def pull(self):
        if not self.enabled:
            return {}
        frame, self.latest = self.latest, None
        stamp = self.stamp
        if frame is None or time.monotonic() - stamp > .5:
            return {}
        data = await asyncio.to_thread(self.encode, frame)
        return {"jpeg": data} if time.monotonic() - stamp <= .5 else {}


class Phone(CameraSession):
    """Use CineRemote for pairing, WebRTC and session teardown. Limit the allowed requests."""

    def __init__(self, host, password):
        super().__init__(host, 2222, password, controller_name="FX3 Director")
        self.frames = Frames()
        self.on_video = self.frames.receive
        self.on_event = self._recording_reply
        self.pending_reads = {}
        self.overlapping_events = {}
        self.updated = asyncio.Event()
        self.failed = None
        self.last_menu = None
        self.uncertain_start = False
        self.uncertain_iso = False

    def _recording_reply(self, kind, reply):
        # A matching tally could belong to a take started or stopped on the phone.
        # A rejection invalidates this session even if it arrives during a later read.
        if kind == "start_recording_response":
            status = pm.enum_name("StartRecordingStatus", reply.status)
            if status == "START_RECORDING_STATUS_FAILED_STORAGE_IS_FULL":
                self.failed = "Recording failed because the phone’s storage is full. Check the phone."
            elif status == "START_RECORDING_STATUS_FAILED":
                self.failed = "The phone rejected Start. Check recording on the phone."
        elif (kind == "stop_recording_response" and
              pm.enum_name("StopRecordingStatus", reply.status) == "STOP_RECORDING_STATUS_FAILED"):
            self.failed = "The phone rejected Stop. Check recording on the phone immediately."

    def _send(self, subordinate_message_id=None, **request):
        # The only non-passive packets are constructed in set_iso_value and record below.
        if len(request) != 1 or not request.keys() <= PASSIVE:
            raise Problem("Unsupported phone command.")
        if "read_property_request" in request:
            number = request["read_property_request"].property_id
            if number not in READ or number in self.pending_reads:
                raise Problem("Unsupported phone reading.")
            # _send increments the ID before handing off to the data channel.
            self.pending_reads[number] = self._msg_id + 1
            self.overlapping_events.pop(number, None)
        return super()._send(subordinate_message_id, **request)

    async def _request(self, **request):
        # Prevent inherited write APIs from queuing futures before the packet guard.
        raise Problem("Unsupported phone command.")

    def _accept_property(self, msg, kind):
        prop = getattr(msg, kind).property
        number = FIELDS.get(prop.WhichOneof("value"))
        if number is None or prop.id not in (0, number):
            return False
        if kind == "property_changed_event":
            if number in self.pending_reads:
                self.overlapping_events[number] = control_value(prop)
            return True
        expected = self.pending_reads.get(number)
        if expected is None or msg.controller_message_id not in (0, expected):
            return False
        del self.pending_reads[number]
        self.updated.set()
        # Arrival order cannot tell us which sample the camera took first.
        # Keep the live update visible and flag a disagreement for a fresh read.
        if number not in self.overlapping_events:
            return True
        if self.overlapping_events[number] == control_value(prop):
            del self.overlapping_events[number]
        return False

    def _on_dc_message(self, data):
        # CineRemote normally stores reads, live events and write echoes alike.
        # Filter before that common callback, keeping the rest of the packet intact.
        if isinstance(data, str):
            return
        try:
            packet = pm.SubordinateMessages.FromString(data)
        except DecodeError:
            return super()._on_dc_message(data)
        filtered = False
        for msg in packet.messages:
            kind = msg.WhichOneof("message")
            if kind == "write_property_response" and msg.write_property_response.HasField("current_value"):
                msg.write_property_response.ClearField("current_value")
                filtered = True
            elif kind in ("property_changed_event", "read_property_response") and not self._accept_property(msg, kind):
                getattr(msg, kind).ClearField("property")
                filtered = True
        super()._on_dc_message(packet.SerializeToString() if filtered else data)

    def check_link(self):
        if self.failed:
            raise Problem(self.failed)
        if (self._closing or not self._dc or self._dc.readyState != "open" or
                self._pc and self._pc.connectionState in ("disconnected", "failed", "closed") or
                self.state not in ("connected", "previewing")):
            self.failed = LINK_ERROR
        if self.frames.enabled and time.monotonic() - self.frames.stamp > 2:
            self.failed = STALE_VIDEO
        if self.failed:
            raise Problem(self.failed)

    def read(self, number):
        self._send(read_property_request=pm.msg("ReadPropertyRequest")(property_id=number))

    async def read_all_properties(self):
        for number in READ:
            if number in (18, 20):  # The initial status command requests both.
                continue
            self.read(number)
            await asyncio.sleep(.009)
        await asyncio.sleep(.2)

    async def _wait_for_reads(self, numbers):
        while not self.pending_reads.keys().isdisjoint(numbers):
            self.updated.clear()
            await self.updated.wait()

    async def refresh(self, *numbers):
        # Calls are serialized by the pipe. Never reuse a cached tally after a timeout.
        self.check_link()
        try:
            async with asyncio.timeout(1.2):
                # Some phones omit the echoed ID. Drain overlapping startup
                # reads before requesting fresh values for those fields.
                await self._wait_for_reads(numbers)
                for _ in range(2):
                    for number in numbers:
                        self.read(number)
                    await self._wait_for_reads(numbers)
                    self.check_link()
                    if self.overlapping_events.keys().isdisjoint(numbers):
                        return
                raise Problem("Conflicting phone readings. Check recording on the phone and retry.")
        except TimeoutError:
            self.failed = LINK_ERROR
            raise Problem(self.failed) from None

    def full_control(self):
        mode = self.props.get("state")
        return mode is not None and mode.control_mode == 2

    def snapshot(self):
        self.check_link()
        state = self.props["recording_state"]
        active = busy(state)
        control = self.full_control()
        self.last_menu = iso_menu(self.props)[0]
        # Withhold further starts after an unconfirmed write. A newly observed
        # recording still needs a stop button while the phone allows control.
        ready = control and not self.uncertain_start and not self.uncertain_iso
        # Finalizing a file still locks edits, but there is no recording to stop.
        return dict(recording=active, canRecord=(control and stoppable(state)) if active else ready,
                    rows=readings(self.props, ready and not active))

    async def preview(self):
        self.check_link()
        if self.frames.enabled:
            return {}
        if not self.preview_active:
            await self.refresh(6, 18)
            if busy(self.props["recording_state"]):
                return {"deferred": True}
            fps = self.props.get("cam_framerate")
            fps = fps.playback_frame_rate if fps else None
            if not fps or not fps.num or not fps.den or self.preferred_codec() not in self.hello.encoding_video_codecs:
                raise Problem("The phone did not offer a supported preview format.")
        self.frames.enable(True)
        if not self.preview_active and not await super().start_preview():
            self.failed = STALE_VIDEO
            raise Problem(self.failed)
        try:
            await asyncio.wait_for(self.frames.first.wait(), 1)
        except TimeoutError:
            self.failed = STALE_VIDEO
            raise Problem(self.failed) from None
        self.check_link()
        return {}

    async def set_iso_value(self, target):
        await self.refresh(20, 5, 27, 8, 18)
        menu, value, choices = iso_menu(self.props)
        if (not self.full_control() or busy(self.props["recording_state"]) or self.uncertain_iso or
                not menu or menu != self.last_menu or target not in choices):
            raise Problem("Check the current lens, ISO and standby state on the phone.")
        if target == value:
            return self.snapshot()
        iso = pm.msg("CamSensibilityProperty")(metering_mode=1 if target == "Auto" else 2)
        if target != "Auto":
            iso.sensibility_iso = int(target)
        request = pm.msg("WritePropertyRequest")(property=pm.Property(id=8, cam_sensibility=iso))
        self.uncertain_iso = True
        super()._send(write_property_request=request)
        # A reply alone does not confirm the setting. Only retry the read.
        for delay in (.45, .15, .15):
            await asyncio.sleep(delay)
            await self.refresh(5, 8, 18)
            if self.props["active_cam"].camera_id != menu[0]:
                break
            if iso_menu(self.props)[1] == target:
                self.uncertain_iso = False
                return self.snapshot()
        raise Problem("ISO was not confirmed. Check the phone and reconnect before adjusting ISO.")

    async def record(self, start):
        await self.refresh(20, 18)
        if not self.full_control():
            raise Problem("The phone allows monitoring only.")
        state = self.props["recording_state"]
        if start:
            if busy(state) or self.uncertain_start or self.uncertain_iso:
                raise Problem("Check the phone before starting another recording.")
            self.uncertain_start = True
            super()._send(start_recording_request=pm.msg("StartRecordingRequest")(dim_screen=False))
        else:
            if not stoppable(state):
                raise Problem("No active recording to stop. Check the phone.")
            super()._send(stop_recording_request=pm.msg("StopRecordingRequest")())
        # Recording is independent of the preview. Keep receiving frames during the transition.
        for delay in (.12, .15, .25, .35, .45):
            await asyncio.sleep(delay)
            await self.refresh(18)
            state = self.props["recording_state"]
            confirmed = (state.is_recording and not state.is_recording_paused) if start else not busy(state)
            if confirmed:
                self.uncertain_start = False
                return self.snapshot()
        raise Problem("Recording change not confirmed. Check the phone immediately.")

    async def command(self, action, value):
        self.check_link()
        if action == "status":
            await self.refresh(20, 18)
            return self.snapshot()
        if action == "preview":
            return await self.preview()
        elif action == "pause":
            # Avoid renegotiating media when switching to HDMI or back.
            self.frames.enable(False)
        elif action == "frame":
            packet = await self.frames.pull()
            self.check_link()
            return packet
        elif action == "setISO":
            return await self.set_iso_value(value)
        elif action in ("start", "stop"):
            return await self.record(action == "start")
        else:
            raise Problem("Unsupported phone command.")
        return {}


class Bridge:
    def __init__(self):
        self.phone = None
        self.last_id = 0
        self.done = False

    async def close(self):
        self.done = True
        if self.phone:
            await self.phone.close()

    async def dispatch(self, request):
        action = request.get("action")
        if action == "close":
            await self.close()
            return {}
        if action == "open":
            if self.phone:
                raise Problem("A phone session is already open.")
            host, password = request.get("host"), request.pop("password", None)
            try:
                ip = ipaddress.IPv4Address(host) if isinstance(host, str) else None
            except ValueError:
                ip = None
            if not ip or not any(ip in subnet for subnet in LOCAL):
                raise Problem("Enter the phone’s local Wi-Fi IPv4 address.")
            if (not isinstance(password, str) or not 1 <= len(password.encode()) <= 256 or
                    any(ord(char) < 32 or 127 <= ord(char) <= 159 for char in password)):
                raise Problem("Enter the Remote Camera password.")
            self.phone = Phone(str(ip), password)
            del password
            try:
                await self.phone.connect(timeout=15, busy_retry_secs=0)
            finally:
                self.phone.password = None
                if self.phone._sig:
                    self.phone._sig.password = None
            status = await self.phone.command("status", None)
            if ident := phone_id(self.phone.remote_info):
                status["phoneID"] = ident
            return status
        if not self.phone:
            raise Problem("Connect the phone first.")
        return await self.phone.command(action, request.get("value"))

    async def reply(self, request):
        ident = request.get("id") if isinstance(request, dict) else None
        if type(ident) is not int or not 0 < ident < 2**63:
            return dict(id=0, ok=False, error="Invalid phone request.")
        if self.done or ident <= self.last_id:
            return dict(id=ident, ok=False, error="Expired phone request.")
        self.last_id = ident
        action = request.get("action")
        try:
            async with asyncio.timeout(38 if action == "open" else 14.5 if action == "preview" else 9):
                fields = await self.dispatch(request)
                return dict(id=ident, ok=True, **fields)
        except Problem as error:
            message = str(error)
        except AuthError:
            message = "Pairing failed. Check the Remote Camera password."
        except (TimeoutError, OSError, SessionError):
            message = LINK_ERROR
        except Exception:
            message = "Camera request failed. Check the phone before reconnecting."
        return dict(id=ident, ok=False, error=message)


async def run():
    # No automatic reconnect, credentials on the command line, proxy or network listener.
    os.environ["no_proxy"] = os.environ["NO_PROXY"] = "*"
    logging.disable(logging.CRITICAL)
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(sig, asyncio.current_task().cancel)
    reader = asyncio.StreamReader(limit=8192)
    incoming, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    outgoing, protocol = await loop.connect_write_pipe(asyncio.streams.FlowControlMixin, sys.stdout.buffer)
    writer = asyncio.StreamWriter(outgoing, protocol, None, loop)
    bridge = Bridge()
    try:
        while not bridge.done:
            line = await reader.readline()
            if not line:
                break
            try:
                request = json.loads(line)
            except (ValueError, RecursionError):
                request = None
            del line
            result = await bridge.reply(request)
            encoded = json.dumps(result, separators=(",", ":")).encode() + b"\n"
            if len(encoded) >= 4 * 1024 * 1024:
                encoded = (json.dumps(dict(id=result["id"], ok=False, error="Preview too large.")) + "\n").encode()
            writer.write(encoded)
            await asyncio.wait_for(writer.drain(), 3)
    finally:
        await bridge.close()
        incoming.close()
        writer.close()


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        from importlib.metadata import version
        for line in Path(__file__).with_name("requirements-mac.lock").read_text().splitlines():
            package, pinned = line.split("==")
            if version(package) != pinned:
                sys.exit(f"Expected {package} {pinned}. Check the Blackmagic Camera environment.")
        print("Blackmagic Camera bridge ready")
        sys.exit(0)
    if sys.argv[1:]:
        sys.exit(2)
    try:
        asyncio.run(run())
    except (Exception, KeyboardInterrupt, asyncio.CancelledError):
        sys.exit(1)
