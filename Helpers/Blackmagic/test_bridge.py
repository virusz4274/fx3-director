"""Offline bridge checks. No discovery, network connections, device files or saved footage."""
import asyncio
import base64
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

import av

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bridge import AuthError, Bridge, Phone, Problem, phone_id, pm


def image(pts, w=320, h=180):
    frame = av.VideoFrame(w, h, "yuv420p")
    for plane in frame.planes:
        plane.update(bytes([128]) * plane.buffer_size)
    frame.pts = pts
    return frame


class Channel:
    """In-memory phone speaking the actual protobuf protocol over a fake data channel."""
    readyState = "open"
    ignore = False
    lose = None
    record_status = 1
    on_read = None

    def __init__(self, camera):
        self.camera = camera
        self.sent = []
        self.commands = []
        self.props = {
            3: dict(available_percentage=.73),
            4: dict(storage_device=dict(runtime_secs=3662, name="private-media")),
            5: dict(camera_id="private-lens"),
            6: dict(playback_frame_rate=dict(num=24000, den=1001)),
            7: dict(shutter_speed=dict(num=1, den=60)),
            8: dict(metering_mode=1, sensibility_iso=520),
            10: dict(metering_mode=2, white_balance_kelvin=4200),
            12: dict(is_auto=True),
            18: dict(is_recording=False),
            19: dict(width=3840, height=2160),
            20: dict(control_mode=2),
            22: dict(cameras=[dict(id="private-lens", lens=dict(type=4, focal_length_mm=26))]),
            27: dict(camera_id="private-lens", sensibility_iso_min=100, sensibility_iso_max=1600),
            33: dict(aperture=2.2),
        }

    def send(self, wire):
        out, = pm.ControllerMessages.FromString(wire).messages
        kind = out.WhichOneof("message")
        self.sent.append(kind)
        packet = pm.SubordinateMessages()
        msg = packet.messages.add(message_id=len(self.sent))
        if kind == "read_property_request":
            pid = out.read_property_request.property_id
            if self.lose == pid:
                return
            msg.read_property_response.property.CopyFrom(pm.Property(
                id=pid, **{pm.PROPERTY_FIELD[pid]: self.props[pid]}))
            if self.on_read:
                self.on_read(pid, out.message_id, msg)
        elif kind == "write_property_request":
            change = out.write_property_request
            assert not change.override_confirm and change.property.id == 8
            assert change.property.WhichOneof("value") == "cam_sensibility"
            value = change.property.cam_sensibility
            self.commands.append((value.metering_mode, value.sensibility_iso))
            if not self.ignore:
                self.props[8] = dict(metering_mode=value.metering_mode, sensibility_iso=value.sensibility_iso)
            msg.write_property_response.status = 1
        elif kind in ("start_recording_request", "stop_recording_request"):
            self.commands.append(kind)
            if not self.ignore:
                running = kind == "start_recording_request"
                self.props[18] = dict(is_recording=running, is_writing_to_storage=running)
            getattr(msg, kind.replace("request", "response")).status = self.record_status
        elif kind == "start_preview_request":
            fps = out.start_preview_request.frame_rate
            assert (fps.num, fps.den) == (24000, 1001)
            self.camera.on_video(image(1))
            self.camera._first_frame.set()
            return
        elif kind == "disconnect_event":
            return
        else:
            raise AssertionError(kind)
        self.camera._on_dc_message(packet.SerializeToString())

    def close(self):
        self.readyState = "closed"


class PhoneTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.app = Bridge()
        self.c = self.app.phone = Phone("fixture.invalid", "private-password")
        self.phone = self.c._dc = Channel(self.c)
        self.c.state = "connected"
        self.c.hello = pm.msg("HelloResponse")(encoding_video_codecs=[2])
        self.enterContext(patch("bridge.asyncio.sleep"))
        await self.c.read_all_properties()
        self.status = await self.run_command("status")

    async def run_command(self, action, ok=True, **kwargs):
        ident = self.app.last_id + 1
        response = await self.app.reply(dict(action=action, id=ident, **kwargs))
        self.assertEqual(response["id"], ident)
        self.assertEqual(response["ok"], ok, response.get("error"))
        self.assertNotIn("private-", json.dumps(response))
        return response

    async def test_status_and_only_iso_is_editable(self):
        rows = {r["id"]: r for r in self.status["rows"]}
        self.assertTrue(self.status["canRecord"])
        self.assertFalse(self.status["recording"])
        for name, value in dict(iso="Auto", aperture="f/2.2", shutter="1/60 s", battery="73%",
                                remaining="01:01:02", whiteBalance="Kelvin", kelvin="4200 K",
                                focus="AF", lens="Front 26 mm", liveISO="520").items():
            self.assertEqual(rows[name]["value"], value)
        self.assertIn("3840 × 2160", rows["format"]["value"])
        self.assertEqual([row["id"] for row in rows.values() if row["choices"]], ["iso"])
        self.assertEqual(rows["iso"]["choices"][:2], ["Auto", "100"])
        self.assertEqual(rows["iso"]["choices"][-1], "1600")
        self.assertNotIn("start_preview_request", self.phone.sent)

    async def test_monitor_only_and_restricted_commands(self):
        self.phone.props[20] = dict(control_mode=1)
        status = await self.run_command("status")
        self.assertFalse(status["canRecord"])
        self.assertFalse(any(row["choices"] for row in status["rows"]))
        for action in ("setISO", "start", "stop", "setShutter", "record"):
            await self.run_command(action, False, value="400")
        with self.assertRaises(Problem):
            await self.c.set_white_balance(5000)
        with self.assertRaises(Problem):
            self.c.read(pm.prop_id("slate"))
        await self.run_command("preview")
        self.assertEqual(self.phone.commands, [])

    async def test_iso_requires_current_lens_range_idle_and_exact_readback(self):
        for bad in ("0400", "2000", "399", 400, "50"):
            await self.run_command("setISO", False, value=bad)
        self.phone.props[5]["camera_id"] = "changed"
        await self.run_command("setISO", False, value="400")
        self.phone.props[5]["camera_id"] = "private-lens"
        await self.run_command("setISO", value="400")
        await self.run_command("setISO", value="400")
        await self.run_command("setISO", value="Auto")
        self.phone.ignore = True
        await self.run_command("setISO", False, value="400")
        await self.run_command("setISO", False, value="400")
        self.assertEqual(self.phone.commands, [(2, 400), (1, 0), (2, 400)])
        self.assertFalse((await self.run_command("status"))["canRecord"])

    async def test_start_observed_on_phone_does_not_suspend_media(self):
        await self.run_command("preview")
        result = await self.run_command("start")
        self.assertTrue(result["recording"])
        self.assertFalse((await self.app.reply(dict(id=result["id"], action="start")))["ok"])
        await self.run_command("start", False)
        await self.run_command("setISO", False, value="400")
        self.c.on_video(image(2))
        self.assertIn("jpeg", await self.run_command("frame"))
        self.assertFalse((await self.run_command("stop"))["recording"])
        await self.run_command("stop", False)
        self.assertEqual(self.phone.commands, ["start_recording_request", "stop_recording_request"])
        self.assertEqual(self.phone.sent.count("start_preview_request"), 1)

    async def test_ack_alone_never_confirms_or_replays_start(self):
        self.phone.ignore = True
        await self.run_command("start", False)
        result = await self.run_command("status")
        self.assertFalse(result["recording"])
        self.assertFalse(result["canRecord"])
        await self.run_command("start", False)
        self.assertEqual(self.phone.commands, ["start_recording_request"])

    async def test_stop_requires_idle(self):
        self.phone.ignore = True
        self.phone.props[18] = dict(is_recording=True)
        await self.run_command("stop", False)
        self.assertTrue((await self.run_command("status"))["recording"])
        self.assertEqual(self.phone.commands, ["stop_recording_request"])

    async def rejected_with_matching_tally(self, action, status):
        # The phone changes state independently while rejecting the Mac's command.
        self.phone.props[18] = dict(is_recording=action == "stop")
        self.phone.record_status = status
        result = await self.run_command(action, False)
        self.assertEqual(self.phone.props[18]["is_recording"], action == "start")
        self.assertNotIn("recording", result)
        await self.run_command("stop", False)
        await self.run_command("start", False)
        self.assertEqual(self.phone.commands, [action + "_recording_request"])
        return result["error"]

    async def test_failed_start_does_not_claim_an_external_recording(self):
        await self.rejected_with_matching_tally("start", 2)

    async def test_storage_full_start_does_not_claim_an_external_recording(self):
        error = await self.rejected_with_matching_tally("start", 3)
        self.assertIn("storage", error.lower())

    async def test_failed_stop_is_not_confirmed_by_an_idle_tally(self):
        await self.rejected_with_matching_tally("stop", 2)

    async def test_storage_finalization_locks_controls_without_offering_stop(self):
        self.phone.props[18] = dict(is_writing_to_storage=True)
        status = await self.run_command("status")
        self.assertTrue(status["recording"])
        self.assertFalse(status["canRecord"])
        self.assertFalse(any(row["choices"] for row in status["rows"]))
        await self.run_command("stop", False)
        self.assertEqual(self.phone.commands, [])
        for state in (dict(is_recording=True), dict(is_recording_paused=True), {}):
            self.phone.props[18] = state
            self.assertTrue((await self.run_command("status"))["canRecord"])

    async def test_defer_media_while_recording_paused_or_writing(self):
        for key in ("is_recording", "is_writing_to_storage", "is_recording_paused"):
            self.phone.props[18] = {key: True}
            self.assertTrue((await self.run_command("status"))["recording"])
            self.assertTrue((await self.run_command("preview"))["deferred"])
            await self.run_command("start", False)
        self.assertNotIn("start_preview_request", self.phone.sent)
        self.phone.props[18] = {}
        await self.run_command("preview")
        self.assertIn("start_preview_request", self.phone.sent)

    async def test_frames_are_latest_only_and_pause_discards(self):
        await self.run_command("preview")
        self.c.on_video(image(2, 1080, 1920))
        frame = await self.run_command("frame")
        decoded, = av.CodecContext.create("mjpeg", "r").decode(av.Packet(base64.b64decode(frame["jpeg"])))
        self.assertEqual((decoded.width, decoded.height), (720, 1280))
        for pts in (2, 1, None):
            self.c.on_video(image(pts))
            self.assertNotIn("jpeg", await self.run_command("frame"))
        self.c.on_video(image(3))
        await self.run_command("pause")
        self.assertNotIn("jpeg", await self.run_command("frame"))
        self.phone.props[18] = dict(is_recording=True)
        asyncio.get_running_loop().call_soon(self.c.on_video, image(4))
        await self.run_command("preview")
        self.assertIn("jpeg", await self.run_command("frame"))
        self.assertEqual(self.phone.sent.count("start_preview_request"), 1)

    async def test_stalled_media_or_lost_connection_invalidates_status(self):
        await self.run_command("preview")
        self.c.frames.stamp -= 3
        await self.run_command("frame", False)
        self.c.on_video(image(2))
        await self.run_command("status", False)
        await self.run_command("start", False)
        self.assertEqual(self.phone.commands, [])

    async def test_lost_channel_blocks_stale_status_and_mutations(self):
        self.phone.readyState = "closed"
        await self.run_command("status", False)
        self.phone.readyState = "open"
        await self.run_command("setISO", False, value="400")
        await self.run_command("start", False)
        self.assertEqual(self.phone.commands, [])

    async def test_invalid_rate_and_oversize_frame(self):
        self.phone.props[6]["playback_frame_rate"]["den"] = 0
        await self.run_command("preview", False)
        self.assertNotIn("start_preview_request", self.phone.sent)
        self.phone.props[6]["playback_frame_rate"]["den"] = 1001
        await self.run_command("preview")
        with patch("bridge.JPEG_LIMIT", 50):
            await self.run_command("frame", False)

    async def test_missing_tally_never_reuses_cached_status(self):
        self.phone.lose = 18
        await self.run_command("status", False)
        self.phone.lose = None
        await self.run_command("start", False)
        self.assertEqual(self.phone.commands, [])

    async def test_unsolicited_tally_does_not_replace_a_missing_read(self):
        def substitute(pid, ident, msg):
            if pid == 18:
                msg.property_changed_event.property.CopyFrom(pm.Property(id=18, recording_state={}))

        self.phone.on_read = substitute
        await self.run_command("status", False)
        self.phone.on_read = None
        await self.run_command("start", False)
        self.assertEqual(self.phone.commands, [])

    async def test_write_echo_does_not_confirm_iso_without_a_read(self):
        def substitute(pid, ident, msg):
            if pid == 8 and self.phone.commands:
                msg.write_property_response.current_value.CopyFrom(
                    pm.Property(id=8, cam_sensibility=self.phone.props[8]))

        self.phone.on_read = substitute
        await self.run_command("setISO", False, value="400")
        self.assertTrue(self.c.uncertain_iso)
        self.assertEqual(self.phone.commands, [(2, 400)])

    async def test_read_matches_the_echoed_request_id_when_present(self):
        def echo(pid, ident, msg):
            msg.controller_message_id = ident if pid != 18 else ident - 1

        self.phone.on_read = echo
        await self.run_command("status", False)

    async def test_older_read_does_not_overwrite_a_live_tally_change(self):
        reads = []

        def changed(pid, ident, msg):
            msg.controller_message_id = ident
            if pid == 18:
                reads.append(ident)
                self.phone.props[18] = dict(is_recording=True)
                packet = pm.SubordinateMessages()
                packet.messages.add().property_changed_event.property.CopyFrom(
                    pm.Property(id=18, recording_state=dict(is_recording=True)))
                self.c._on_dc_message(packet.SerializeToString())

        self.phone.on_read = changed
        self.assertTrue((await self.run_command("status"))["recording"])
        self.assertEqual(len(reads), 2)
        self.phone.on_read = None
        self.phone.props[18] = dict(is_recording=False)
        self.assertFalse((await self.run_command("status"))["recording"])

    async def test_persistent_conflict_cannot_authorize_a_start(self):
        def disagree(pid, ident, msg):
            if pid == 18:
                packet = pm.SubordinateMessages()
                packet.messages.add().property_changed_event.property.CopyFrom(
                    pm.Property(id=18, recording_state=dict(is_recording=False)))
                self.c._on_dc_message(packet.SerializeToString())

        self.phone.props[18] = dict(is_recording=True)
        self.phone.on_read = disagree
        await self.run_command("start", False)
        self.assertEqual(self.phone.commands, [])

    async def test_timecode_and_auto_iso_fluctuations_do_not_invalidate_control(self):
        def updated(pid, ident, msg):
            if pid not in (8, 18):
                return
            packet = pm.SubordinateMessages()
            event = packet.messages.add().property_changed_event.property
            event.CopyFrom(msg.read_property_response.property)
            if pid == 18:
                event.recording_state.system_timecode.seconds = 42
            elif event.cam_sensibility.metering_mode == 1:
                event.cam_sensibility.sensibility_iso = 640
            self.c._on_dc_message(packet.SerializeToString())

        self.phone.on_read = updated
        await self.run_command("setISO", value="400")
        self.assertEqual(self.phone.commands, [(2, 400)])

    async def test_delayed_startup_read_cannot_confirm_a_new_preview_check(self):
        self.phone.lose = 6
        await self.c.read_all_properties()
        await self.run_command("status")  # A missing optional reading doesn't block unrelated checks.
        packet = pm.SubordinateMessages()
        packet.messages.add().read_property_response.property.CopyFrom(
            pm.Property(id=6, cam_framerate=self.phone.props[6]))
        asyncio.get_running_loop().call_soon(self.c._on_dc_message, packet.SerializeToString())
        await self.run_command("preview", False)
        self.assertNotIn("start_preview_request", self.phone.sent)

    async def test_close_is_polite_and_blocks_new_requests(self):
        await self.run_command("close")
        await self.app.close()
        await self.run_command("status", False)
        self.assertEqual(self.phone.sent.count("disconnect_event"), 1)
        self.assertEqual(self.phone.readyState, "closed")


class PipeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch("bridge.asyncio.sleep"))

    async def open_fixture(self, info):
        async def connected(camera, timeout, busy_retry_secs):
            self.assertEqual(busy_retry_secs, 0)
            camera._dc = Channel(camera)
            camera.state = "connected"
            camera.remote_info = info
            await camera.read_all_properties()

        app = Bridge()
        with patch.object(Phone, "connect", connected):
            opened = await app.reply(dict(id=1, action="open", host="10.1.2.3", password="private-password"))
        self.addAsyncCleanup(app.close)
        return app, opened

    async def test_open_reads_camera_without_enabling_preview(self):
        ident = "4cdf8619-113a-4043-bcff-93edd5c771ef"
        app, opened = await self.open_fixture(dict(uuid=ident.upper(), device_name="private-name"))
        self.assertTrue(opened["ok"])
        self.assertTrue(opened["canRecord"])
        self.assertEqual(opened["phoneID"], ident)
        self.assertEqual(set(opened), {"id", "ok", "rows", "recording", "canRecord", "phoneID"})
        self.assertNotIn("private-", json.dumps(opened))
        self.assertEqual(set(app.phone._dc.sent), {"read_property_request"})
        status = await app.reply(dict(id=2, action="status"))
        self.assertTrue(status["ok"])
        self.assertNotIn(ident, json.dumps(status))
        self.assertNotIn("phoneID", status)
        self.assertFalse((await app.reply(dict(id=3, action="open")))["ok"])

    async def test_missing_or_invalid_uuid_still_allows_a_one_time_connection(self):
        # A connected CameraSession always supplies a dictionary to its property handlers.
        for invalid in (None, [], "unexpected"):
            self.assertIsNone(phone_id(invalid))
        for info in ({}, {"uuid": 42}, {"uuid": "private-name"}, {"uuid": "0" * 32},
                     {"uuid": "00000000-0000-0000-0000-000000000000"},
                     {"uuid": "4cdf861-9113a-4043-bcff-93edd5c771ef"}):
            with self.subTest(info=info):
                _, opened = await self.open_fixture(info)
                self.assertTrue(opened["ok"])
                self.assertNotIn("phoneID", opened)
                self.assertNotIn("private-", json.dumps(opened))

    async def test_failed_initial_status_does_not_return_phone_id(self):
        ident = "4cdf8619-113a-4043-bcff-93edd5c771ef"
        with patch.object(Phone, "command", side_effect=Problem("Status unavailable.")):
            _, opened = await self.open_fixture(dict(uuid=ident))
        self.assertFalse(opened["ok"])
        self.assertNotIn("phoneID", opened)
        self.assertNotIn(ident, json.dumps(opened))

    async def test_local_address_only_and_no_credentials_in_errors(self):
        app = Bridge()
        with patch.object(Phone, "connect", side_effect=AuthError("private-password")) as connect:
            for host in ["fixture.invalid", "127.0.0.1", "192.0.2.1", "10.0.0.1:4444", 42]:
                result = await app.reply(dict(action="open", id=app.last_id + 1, host=host,
                                              password="private-password"))
                self.assertFalse(result["ok"])
                connect.assert_not_called()
            result = await app.reply(dict(action="open", id=app.last_id + 1, host="192.168.20.40",
                                          password="private-password"))
            self.assertFalse(result["ok"])
            connect.assert_awaited_once()
            self.assertNotIn("private-password", json.dumps(result))
            self.assertIsNone(app.phone.password)
            self.assertEqual(app.phone.port, 2222)

    def test_framed_replies_in_isolated_interpreter(self):
        script = Path(__file__).with_name("bridge.py")
        run = subprocess.run([sys.executable, "-I", "-B", "-u", str(script)], text=True, timeout=8,
                             input='{"id":1,"action":"status"}\n{"id":2,"action":"close"}\n',
                             capture_output=True, check=True)
        self.assertEqual(run.stderr, "")
        self.assertEqual([(r["id"], r["ok"]) for r in map(json.loads, run.stdout.splitlines())],
                         [(1, False), (2, True)])


if __name__ == "__main__":
    unittest.main()
