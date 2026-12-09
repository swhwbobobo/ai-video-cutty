#!/usr/bin/env python3
"""Local, fail-closed time-only smart trim. Python standard library + FFmpeg.

Complete H.264 GOPs are copied; only incomplete boundary GOPs are encoded.
No target-size/transform handling and no silent whole-clip fallback on failure.
All intermediate output is private; publish only after decode/copy verification.
"""

import argparse
import bisect
import ctypes
import hashlib
import json
import math
import os
import plistlib
from pathlib import Path
import signal
import shutil
import stat
import subprocess
import sys
import tempfile
from fractions import Fraction


class TrimError(Exception):
    pass


class Cancelled(TrimError):
    pass


def file_revision(path):
    item = os.stat(path)
    return item.st_dev, item.st_ino, item.st_size, item.st_mtime_ns, item.st_ctime_ns


def variable_frame_index(runner, source, descriptor=None, declared_count=None):
    query = ("-select_streams", "v:0", "-show_frames", "-show_entries", "frame=best_effort_timestamp,key_frame")
    limit = 8 * 1024 * 1024

    def checked(rows):
        previous = None
        for row in rows:
            if row.get("key_frame") not in (0, 1) or "best_effort_timestamp" not in row:
                raise TrimError("无法读取完整帧时间和关键帧标记。")
            stamp = int(row["best_effort_timestamp"])
            if previous is not None and stamp <= previous:
                raise TrimError("视频帧时间不连续或重复；未保存结果。")
            previous = stamp
        return rows

    def inspect():
        return checked(runner.probe(source, *query).get("frames", []))

    if descriptor is None:
        return inspect()
    try:
        info = os.fstat(descriptor)
        # Only the preview's anonymous descriptor may be modified.
        if not stat.S_ISREG(info.st_mode) or info.st_nlink or info.st_uid != os.geteuid():
            return inspect()
        tool = shutil.which(runner.ffprobe)
        if tool is None:
            return inspect()
        tool_revision = file_revision(tool)
        with open(source, "rb") as original:
            before = file_revision(original.fileno())

            def unchanged():
                return file_revision(source) == before and file_revision(tool) == tool_revision

            digest = hashlib.sha256()
            while block := original.read(2 * 1024 * 1024):
                digest.update(block)
            key = hashlib.sha256(repr((3, digest.digest(), tool, tool_revision, declared_count, query)).encode()).digest()
            if 64 < info.st_size <= limit + 64:
                saved = os.pread(descriptor, info.st_size, 0)
                if saved[:32] == key and hashlib.sha256(saved[64:]).digest() == saved[32:64] and unchanged():
                    return checked(json.loads(saved[64:]))
            if not unchanged():
                return inspect()
            # /dev/fd/0 is seekable, unlike FFmpeg's pipe protocol. Both the
            # digest and the demuxer read this exact open inode, even on rename.
            original.seek(0)
            frames = checked(runner.probe("/dev/fd/0", "-f", "mov", "-enable_drefs", "0", "-use_absolute_path", "0",
                                          *query, input_file=original).get("frames", []))
            if not unchanged():
                return inspect()
            complete = not str(declared_count).isdigit() or int(declared_count) == len(frames)
            if not runner.had_diagnostics and complete and 0 < len(frames) <= 100_000:
                body = json.dumps(frames, separators=(",", ":")).encode()
                if len(body) <= limit:
                    try:
                        os.ftruncate(descriptor, 0)
                        os.pwrite(descriptor, key + hashlib.sha256(body).digest() + body, 0)
                    except OSError:
                        pass  # Index reuse is optional.
            return frames
    except (OSError, ValueError):
        return inspect()


class Runner:
    def __init__(self, ffmpeg, ffprobe, total):
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.total = total
        self.active = None
        self.spawning = False
        self.cancel_requested = False
        self.published = False
        self.had_diagnostics = False
        self.hevc_graph = None

    def cancel(self, *_):
        if self.published or self.cancel_requested:
            return
        self.cancel_requested = True
        if self.spawning:
            return
        raise Cancelled("已取消导出。")

    def run(self, command, input_file=subprocess.DEVNULL, dyld_status=None):
        # Disk-backed capture avoids unbounded pipe/JSON growth on long media.
        # The worker remains cancellable throughout probe/encode/decode stages.
        with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
            try:
                # A signal may arrive after fork but before Popen returns its
                # child handle. Defer it until the finally block can reap it.
                self.spawning = True
                tracing = self.hevc_graph is not None or dyld_status is not None
                environment = dict(os.environ, DYLD_PRINT_LIBRARIES="1") if tracing else None
                self.active = subprocess.Popen(command, stdin=input_file, stdout=output, stderr=errors, env=environment)
                self.spawning = False
                if self.cancel_requested:
                    raise Cancelled("已取消导出。")
                self.active.wait()
                errors.seek(0, os.SEEK_END)
                self.had_diagnostics = errors.tell() != 0
                errors.seek(max(0, errors.tell() - 6000))
                if self.active.returncode != (0 if dyld_status is None else dyld_status):
                    raise TrimError(errors.read().decode("utf-8", "replace"))
                if tracing:
                    errors.seek(0)
                    log = errors.read(1024 * 1024 + 1)
                    if dyld_status is not None:
                        return log
                    try:
                        loaded = hevc_loaded_files(command[0], log)
                        if any(k in self.hevc_graph and self.hevc_graph[k] != v for k, v in loaded.items()):
                            raise ValueError("tool changed")
                        self.hevc_graph.update(loaded)
                    except (OSError, ValueError):
                        self.hevc_graph[""] = None  # Disable only the optional receipt.
                output.seek(0, os.SEEK_END)
                if output.tell() > 128 * 1024 * 1024:
                    raise TrimError("素材分析数据超过 128 MiB 安全上限；已停止。")
                output.seek(0)
                return output.read()
            finally:
                self.spawning = False
                if self.active is not None and self.active.poll() is None:
                    self.active.terminate()
                    try:
                        self.active.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        self.active.kill()
                        self.active.wait()
                self.active = None

    def ff(self, *args):
        return self.run([self.ffmpeg, "-hide_banner", "-nostdin", "-v", "error", "-xerror", *map(str, args)])

    def probe(self, path, *args, input_file=subprocess.DEVNULL):
        command = [self.ffprobe, "-v", "error", *args, "-of", "json", str(path)]
        return json.loads(self.run(command, input_file=input_file))

    def progress(self, fraction, message=None):
        if message:
            print("cutty_status=" + message, flush=True)
        print("out_time_us=" + str(round(self.total * 1_000_000 * fraction)), flush=True)
        print("progress=continue", flush=True)


def number(value):
    return format(float(value), ".9f")


def split_segments(start, end, keys, total_frames):
    """Frame-index, half-open intervals. Do not recode a complete final GOP."""
    boundaries = sorted(set([*keys, total_frames]))
    copy_start = next((k for k in boundaries if k >= start), end)
    copy_end = max((k for k in boundaries if k <= end), default=start)
    if copy_start >= copy_end:
        return [("encode", start, end)]
    pieces = []
    if start < copy_start:
        pieces.append(("encode", start, copy_start))
    pieces.append(("copy", copy_start, copy_end))
    if copy_end < end:
        pieces.append(("encode", copy_end, end))
    return pieces


def frame_hashes(runner, path, start=0, count=None):
    args = ["-i", str(path), "-map", "0:v:0", "-an"]
    if count is not None:
        args += ["-vf", "trim=start_frame=%d:end_frame=%d,setpts=PTS-STARTPTS" % (start, start + count)]
    data = runner.ff(*args, "-fps_mode", "passthrough", "-f", "framemd5", "-")
    return [line.split(",")[-1].strip() for line in data.decode().splitlines()
            if line and not line.startswith("#")]


COPY_H264 = ("-c:v", "copy", "-bsf:v", "h264_mp4toannexb")


def write_h264_segment(runner, source, destination, first, last, fps, seek_origin, codec):
    # Count frames: stopping on DTS can leak the next GOP when B pictures reorder.
    runner.ff("-ss", number(seek_origin + Fraction(first, 1) / fps), "-i", source,
              "-frames:v", str(last - first), "-map", "0:v:0", "-an",
              *codec, "-f", "mpegts",
              "-mpegts_flags", "+resend_headers", "-muxdelay", "0", "-n", destination)


VIDEO_FIELDS = ("codec_name", "width", "height", "pix_fmt")
COPY_FIELDS = VIDEO_FIELDS + ("profile", "color_range", "color_space", "color_transfer", "color_primaries")
GEOMETRY_FIELDS = ("sample_aspect_ratio", "field_order")


def checked_video(metadata, original, fields):
    tracks = [s for s in metadata["streams"] if s["codec_type"] == "video"]
    if len(tracks) != 1:
        raise TrimError("导出视频轨数量不匹配。")
    for key in fields:
        if original.get(key) != tracks[0].get(key):
            raise TrimError("导出视频参数发生意外改变：" + key)
    return tracks[0]


def validate_frames(runner, source, output, stream, start, end, pieces, constant_rate=None):
    # Full decode also rejects broken SPS/PPS, missing references and bad joins.
    output_hashes = frame_hashes(runner, output)
    if len(output_hashes) != end - start:
        raise TrimError("拼接帧数不匹配：需要 %d 帧，实际 %d 帧；未保存结果。" % (end - start, len(output_hashes)))
    for mode, first, last in pieces:
        if mode == "copy":
            original = frame_hashes(runner, source, first, last - first)
            actual = output_hashes[first - start:last - start]
            if original != actual:
                raise TrimError("原码流保留区的解码画面与原片不一致；已停止，未退回整段压缩。")
    result = runner.probe(output, "-show_streams", "-show_format")
    video = checked_video(result, stream, VIDEO_FIELDS)
    fps = float(Fraction(stream["avg_frame_rate"]))
    if abs(float(video.get("start_time", 0))) > 0.5 / fps:
        raise TrimError("拼接后视频起始时间不正确；未保存结果。")
    if constant_rate is not None:
        packets = video_packets(runner, output, "pts")
        timestamps = sorted(int(p["pts"]) for p in packets)
        base = float(Fraction(video["time_base"]))
        # The intermediate MPEG-TS clock has 90,000 ticks per second.
        tolerance = base + 1 / 90000 + 0.000002
        if len(timestamps) != end - start or any(
                abs(t * base - i / float(constant_rate)) > tolerance for i, t in enumerate(timestamps)):
            raise TrimError("拼接后的显示时间与原片不一致；未保存结果。")
    return result


def verify_audio_packets(original, actual, start, duration, sample_rate):
    # Exact payloads, contiguous demux order and sample-accurate timestamps.
    # Monotonic audio PTS let us locate the first packet once, even for silence
    # where thousands of different packets can share the same payload hash.
    tolerance = 1 / sample_rate + 0.000002
    times = [float(p["pts_time"]) - start for p in original]
    if any(not math.isfinite(t) for t in times) or any(a >= b for a, b in zip(times, times[1:])):
        raise TrimError("无法验证音频包时间顺序；未保存结果。")
    if actual:
        first_time = float(actual[0]["pts_time"])
        # Prefer the closest timestamp; at single-sample packet sizes more
        # than one timestamp may be inside the rounding tolerance.
        insertion = bisect.bisect_left(times, first_time)
        candidates = [i for i in (insertion - 1, insertion) if 0 <= i < len(times)
                      and original[i]["data_hash"] == actual[0]["data_hash"]]
        if not candidates:
            raise TrimError("音频选区首包校验失败；未保存结果。")
        first = min(candidates, key=lambda i: abs(times[i] - first_time))
        for offset, packet in enumerate(actual):
            i = first + offset
            timestamp = float(packet["pts_time"])
            if (i >= len(times) or not math.isfinite(timestamp)
                    or timestamp > duration + tolerance or abs(timestamp - times[i]) > tolerance
                    or original[i]["data_hash"] != packet["data_hash"]):
                raise TrimError("音频包内容或同步时间校验失败；未保存结果。")
        after = first + len(actual)
    else:
        first = after = 0
    # Boundary packets may be clipped by the container edit list. Every
    # complete packet must survive, including on late tracks.
    for i, (time, packet) in enumerate(zip(times, original)):
        length = float(packet.get("duration_time", 0))
        if time >= -tolerance and time + length <= duration - tolerance and not first <= i < after:
            raise TrimError("导出缺少选区内音频包；未保存结果。")


def selected_audio_index(runner, source, start, windows):
    """Scan every audio packet, retaining only rows that can affect the selection."""
    selected = {index: [] for index in windows}
    previous = {}
    fields = "packet=stream_index,pts_time,duration_time,size,pos:packet_side_data="
    # Stream the full index off disk. It can exceed the JSON capture limit on
    # long media, even when just a few packets are needed for the result.
    with tempfile.NamedTemporaryFile() as index_file:
        runner.run([runner.ffprobe, "-v", "error", "-select_streams", "a", "-show_packets", "-show_entries",
                    fields, "-of", "compact=p=0", "-o", index_file.name, str(source)])
        for line in index_file:
            fields = dict(pair.split(b"=", 1) for pair in line.strip().split(b"|") if pair)
            track = int(fields[b"stream_index"])
            time = float(fields[b"pts_time"]) - start
            length = float(fields.get(b"duration_time", 0))
            if not math.isfinite(time) or time <= previous.get(track, -math.inf):
                raise TrimError("无法验证音频包时间顺序；未保存结果。")
            if not math.isfinite(length) or length < 0:
                raise ValueError("unbounded audio packet duration")
            previous[track] = time
            low, high = windows[track]
            if low <= time <= high:
                row = tuple(fields[key].decode() for key in (b"pts_time", b"duration_time", b"size", b"pos"))
                if int(row[2]) <= 0 or int(row[3]) < 0:
                    raise ValueError("audio packet has no physical index")
                selected[track].append(row)
    return selected


def validate_soundtrack(runner, args, source, output, original_meta, output_meta, start, duration):
    original_streams = [s for s in original_meta["streams"] if s["codec_type"] == "audio"]
    output_streams = [s for s in output_meta["streams"] if s["codec_type"] == "audio"]
    if args.mute:
        if output_streams:
            raise TrimError("静音导出仍包含音轨；未保存结果。")
        return
    if len(original_streams) != len(output_streams):
        raise TrimError("导出丢失了音频轨；未保存结果。")
    fields = ("pts_time", "duration_time", "size", "pos")
    def hashes(path, track, *options):
        names = fields if options else ("pts_time", "duration_time")
        return runner.probe(path, "-select_streams", "a:%d" % track, "-show_packets", *options,
                            "-show_data_hash", "sha256", "-show_entries",
                            "packet=" + ",".join(names) + ",data_hash").get("packets", [])

    fmt = original_meta.get("format", {})
    indexed = (fmt.get("format_name", "").split(",")[0] == "mov"
               and float(fmt.get("duration") or 0) >= max(60, duration * 8) and duration <= 120
               and all(s["codec_name"] == "aac" or s["codec_name"].startswith("pcm_") for s in original_streams))
    actual_tracks = []
    windows = {}
    for track, (before, after) in enumerate(zip(original_streams, output_streams)):
        for key in ("codec_name", "sample_rate", "channels"):
            if before.get(key) != after.get(key):
                raise TrimError("原音频参数发生改变：" + key)
        actual = hashes(output, track)
        if not indexed:
            verify_audio_packets(hashes(source, track), actual, start, duration, int(before["sample_rate"]))
            continue
        actual_tracks.append(actual)
        tolerance = 1 / int(before["sample_rate"]) + 0.000002
        # Keep possible preroll and both neighbours of a match within tolerance;
        # any required complete packet starts at or after -tolerance. An output
        # PTS may exceed B by one tolerance, its source match by a second.
        first = min(0.0, float(actual[0]["pts_time"])) if actual else 0.0
        windows[before["index"]] = (first - 2 * tolerance, duration + 3 * tolerance)

    index = None
    if windows:
        try:
            index = selected_audio_index(runner, source, start, windows)
        except Cancelled:
            raise
        except (TrimError, OSError, KeyError, ValueError):
            pass  # Unusual demuxer/packet layout: retain full demuxed hash proof.
    for track, (before, actual) in enumerate(zip(original_streams, actual_tracks)):
        original = None
        if index is not None:
            wanted = index[before["index"]]
            if not wanted:
                original = []
            else:
                first, last = float(wanted[0][0]), float(wanted[-1][0])
                interval = number(first - 0.25) + "%" + number(last + 0.25)
                try:
                    rows = hashes(source, track, "-read_intervals", interval)
                    rows = [r for r in rows if first <= float(r["pts_time"]) <= last]
                    if [tuple(r.get(k) for k in fields) for r in rows] == wanted:
                        original = rows
                except Cancelled:
                    raise
                except (TrimError, KeyError, ValueError):
                    pass
        if original is None:
            original = hashes(source, track)
        verify_audio_packets(original, actual, start, duration, int(before["sample_rate"]))


def verify_full_packets(before, after, input_indices, output_bases, format_start):
    # A global multiset would incorrectly accept swapped tracks or a reordered
    # GOP. Demux order across tracks can change when the container changes.
    by_stream = {index: [] for index in input_indices}
    for packet in before:
        index = packet["stream_index"]
        if index in by_stream:
            by_stream[index].append(packet)
    cursors = [0] * len(input_indices)
    for packet in after:
        index = packet["stream_index"]
        if not 0 <= index < len(cursors):
            raise TrimError("整段直拷贝含意外轨道。")
        expected = by_stream[input_indices[index]]
        if cursors[index] >= len(expected) or packet["data_hash"] != expected[cursors[index]]["data_hash"]:
            raise TrimError("整段直拷贝的码流或包顺序校验失败。")
        source = expected[cursors[index]]
        delta = float(packet["pts_time"]) - float(source["pts_time"])
        # Whole-file remux normalizes the source container origin to zero.
        # Muting an earlier audio track must still preserve the video's lead-in.
        tolerance = output_bases[index] + 0.000002
        if not math.isfinite(delta) or abs(delta + format_start) > tolerance:
            raise TrimError("整段直拷贝的包显示时间或音画同步发生变化。")
        cursors[index] += 1
    if any(count != len(by_stream[index]) for count, index in zip(cursors, input_indices)):
        raise TrimError("整段直拷贝缺少数据包。")


def h264_boundary_codec(video):
    codec = ["-c:v", "libx264", "-crf", "18", "-preset", "medium", "-pix_fmt", "yuv420p"]
    profile = {"High": "high", "Main": "main", "Baseline": "baseline",
               "Constrained Baseline": "baseline"}.get(video.get("profile"))
    if profile:
        codec += ["-profile:v", profile]
    for field, option in (("color_range", "-color_range"), ("color_space", "-colorspace"),
                          ("color_transfer", "-color_trc"), ("color_primaries", "-color_primaries")):
        if video.get(field) not in (None, "unknown", "unspecified"):
            codec += [option, str(video[field])]
    return codec


def video_packets(runner, path, fields, *options):
    return runner.probe(path, "-select_streams", "v:0", "-show_packets", *options,
                        "-show_entries", "packet=" + fields).get("packets", [])


def constant_rate_keys(runner, source, video, fps):
    # Equal average and nominal rates alone cannot prove constant timing.
    # Check presentation order, while retaining packet flags at their own PTS.
    if fps != Fraction(video.get("r_frame_rate", "0/1")) or not video.get("nb_frames"):
        return None
    packets = video_packets(runner, source, "pts,flags")
    if not packets or len(packets) != int(video["nb_frames"]) or any("pts" not in p for p in packets):
        return None
    pts_flags = sorted((int(p["pts"]), p["flags"]) for p in packets)
    ticks_per_frame = 1 / (fps * Fraction(video["time_base"]))
    numerator, denominator = ticks_per_frame.as_integer_ratio()
    origin = pts_flags[0][0]
    keys = []
    for index, (pts, flags) in enumerate(pts_flags):
        if (index and pts <= pts_flags[index - 1][0]
                or 2 * abs((pts - origin) * denominator - index * numerator) > denominator):
            return None
        if "K" in flags:
            keys.append(index)
    return keys


def indexed_selection(args, ticks, base, origin, video_start, video):
    """Select [A, B) on a sorted frame index in integer source ticks."""
    def boundary(seconds):
        return bisect.bisect_left(ticks, (origin + Fraction(str(seconds))) / base - Fraction(1, 100))
    first, last = boundary(args.start), boundary(args.end)
    if first >= last:
        raise TrimError("A/B 范围内没有完整视频帧。")
    first_time = ticks[first] * base
    if last < len(ticks):
        finish = ticks[last] * base
    elif "duration" in video:
        finish = Fraction(str(video_start)) + Fraction(str(video["duration"]))
    else:
        raise TrimError("无法确定末帧时长；未保存结果。")
    if last == len(ticks) and not args.mute:
        finish = max(finish, origin + Fraction(str(args.end)))
    if finish <= first_time or first_time < origin:
        raise TrimError("视频选区时间无效；未保存结果。")
    return first, last, first_time, finish


def trim_variable_boundary(runner, args, source, final, metadata, video, format_start, video_start, mux_options, mp4):
    """Use verified native passthrough when a VFR selection contains a keyframe.

    Encode keyframe-free selections with their original frame intervals.
    """
    time_base = Fraction(video["time_base"])
    if time_base <= 0:
        raise TrimError("无法确定变帧率素材的时间基准；未保存结果。")
    # Other demuxers may resolve external media outside the source file.
    self_contained = metadata["format"].get("format_name", "").split(",")[0] == "mov"
    frames = variable_frame_index(runner, source, 0 if args.window_frame_index and self_contained else None,
                                  video.get("nb_frames"))
    ticks = [int(frame["best_effort_timestamp"]) for frame in frames]
    origin = Fraction(str(format_start))
    first, last, first_time, finish = indexed_selection(args, ticks, time_base, origin, video_start, video)
    duration = finish - first_time
    if any(frame.get("key_frame") == 1 for frame in frames[first:last]):
        return trim_h264_native(runner, args, source, final, metadata, video, origin,
                                first_time, finish, first, last,
                                "此变帧率选区包含可复制的关键帧；暂不支持保留原码流拼接，未进行整段压缩。")
    count = last - first
    summary = "变帧率边界重编码 %d 帧；保持原帧间隔" % count
    runner.progress(0.12, summary + ("；静音导出" if args.mute else ""))
    filters = "trim=start_frame=%d:end_frame=%d,setpts=PTS-STARTPTS" % (first, last)
    codec = h264_boundary_codec(video)
    runner.ff("-i", source, "-ss", number(first_time - origin), "-i", source,
              "-map", "0:v:0", *([] if args.mute else ["-map", "1:a?"]),
              "-map_metadata", "0", "-map_chapters", "-1", "-vf", filters,
              "-t", number(duration), *codec, "-fps_mode", "passthrough", "-enc_time_base", str(time_base), "-c:a", "copy",
              *(["-tag:v", "avc1"] if mp4 else []), *mux_options, "-n", final)
    runner.progress(0.62, "验证帧间隔、帧数和音画同步…")
    output_meta = validate_frames(runner, source, final, video, first, last, [("encode", first, last)])
    output_video = next(s for s in output_meta["streams"] if s["codec_type"] == "video")
    output_base = Fraction(output_video["time_base"])
    output_data = runner.probe(final, "-select_streams", "v:0", "-show_frames",
                               "-show_entries", "frame=best_effort_timestamp")
    try:
        output_stamps = [int(frame["best_effort_timestamp"]) * output_base for frame in output_data["frames"]]
    except (KeyError, ValueError):
        raise TrimError("无法验证导出帧时间；未保存结果。")
    expected = [(tick - ticks[first]) * time_base for tick in ticks[first:last]]
    tolerance = max(time_base, output_base) * 2
    if len(output_stamps) != count or any(abs(a - b) > tolerance for a, b in zip(expected, output_stamps)):
        raise TrimError("变帧率导出帧间隔与原片不一致；未保存结果。")
    validate_soundtrack(runner, args, source, final, metadata, output_meta, float(first_time), float(duration))
    return summary


def prores_native_index(runner, helper, source, metadata, video, base):
    # Only a caller explicitly advertising this CLI may supply the helper.
    # Older GUI executables use a different argument contract.
    if (not helper or source.suffix.lower() != ".mov" or base.numerator != 1
            or metadata["format"].get("format_name", "").split(",")[0] != "mov"
            or video.get("codec_tag_string") not in ("apco", "apcs", "apcn", "apch", "ap4h", "ap4x")
            or not video.get("id") or "start_pts" not in video):
        return None
    try:
        count, first = int(video["nb_frames"]), int(video["start_pts"])
        rows = json.loads(runner.run([helper, "--cutty-prores-index", str(source), str(video["id"]),
                                      str(base.denominator), str(first), str(count)]))["packets"]
        if not isinstance(rows, list) or len(rows) != count or not rows:
            return None
        previous_pts, previous_end = first - 1, 0
        file_size = source.stat().st_size
        for row in rows:
            pts, pos, size = int(row["pts"]), int(row["pos"]), int(row["size"])
            if (pts <= previous_pts or pos < previous_end or size <= 0 or pos + size > file_size
                    or row["flags"].strip("_") != "K"):
                return None
            row["pts"], row["pos"], row["size"] = pts, str(pos), str(size)
            previous_pts, previous_end = pts, pos + size
        return rows if rows[0]["pts"] == first else None
    except Cancelled:
        raise
    except (OSError, TrimError, ValueError, KeyError, TypeError, AttributeError):
        return None


def trim_prores_copy(runner, args, source, final, metadata, video, format_start, video_start, mux_options):
    """Copy independently decodable ProRes frames and verify packet identity."""
    if not video.get("nb_frames") or "duration" not in video:
        raise TrimError("ProRes 素材缺少帧数或时长，无法安全校验；未保存结果。")
    base = Fraction(video["time_base"])
    if base <= 0:
        raise TrimError("ProRes 素材时间基准无效；未保存结果。")
    index_fields = "pts,flags,pos,size"
    def hashes(path, *options):
        return video_packets(runner, path, index_fields + ",data_hash", *options, "-show_data_hash", "sha256")
    packets = prores_native_index(runner, getattr(args, "prores_index_helper", None), source, metadata, video, base)
    if packets is None:
        packets = video_packets(runner, source, index_fields)
    if len(packets) != int(video["nb_frames"]) or any("pts" not in p or "K" not in p.get("flags", "") for p in packets):
        raise TrimError("ProRes 视频帧无法逐帧验证或存在非独立帧；未保存结果。")
    ticks = [int(p["pts"]) for p in packets]
    if any(a >= b for a, b in zip(ticks, ticks[1:])):
        raise TrimError("ProRes 视频帧时间不连续或重复；未保存结果。")
    origin = Fraction(str(format_start))
    first, last, first_time, finish = indexed_selection(args, ticks, base, origin, video_start, video)
    duration = finish - first_time
    count = last - first
    summary = "ProRes 原码流保留 %d/%d 帧；视频未重编码" % (count, count)
    runner.progress(0.12, summary + ("；静音导出" if args.mute else ""))
    runner.ff("-ss", number(first_time - origin), "-i", source, "-t", number(duration),
              "-map", "0:v:0", *([] if args.mute else ["-map", "0:a?"]),
              "-map_metadata", "0", "-map_chapters", "-1", "-c", "copy", *mux_options, "-n", final)
    runner.progress(0.62, "验证 ProRes 原码流、帧时间和音画同步…")
    # A muted export has no audio payloads to hash. Inspect every stream here
    # so an accidentally retained audio track cannot disappear behind v:0.
    if args.mute:
        result = runner.probe(final, "-show_streams", "-show_format", "-show_packets",
                              "-show_data_hash", "sha256", "-show_entries", "packet=stream_index,pts,data_hash:stream:format")
    else:
        result = runner.probe(final, "-show_streams", "-show_format")
    output = checked_video(result, video, COPY_FIELDS + GEOMETRY_FIELDS)
    def rotations(stream):
        return [item.get("rotation") for item in stream.get("side_data_list", []) if "rotation" in item]
    if rotations(video) != rotations(output):
        raise TrimError("ProRes 旋转信息发生改变；未保存结果。")
    out_base = Fraction(output["time_base"])
    if args.mute:
        out_packets = [p for p in result.get("packets", []) if p["stream_index"] == output["index"]]
    else:
        out_packets = hashes(final)
    if len(out_packets) != count or any("pts" not in p or "data_hash" not in p for p in out_packets):
        raise TrimError("ProRes 导出帧数不匹配；未保存结果。")
    selected = packets[first:last]

    def matches_index(index_rows, hashed_rows):
        return len(index_rows) == len(hashed_rows) and all(
            "data_hash" in row and row.get("flags", "").strip("_") == entry.get("flags", "").strip("_")
            and all(row.get(key) == entry.get(key) for key in ("pts", "pos", "size"))
            for entry, row in zip(index_rows, hashed_rows))

    # Timestamp seeks and packet offsets are demuxer-specific. Let ffprobe hash
    # the demuxed bytes rather than trusting file offsets as raw payloads. Only
    # use a bounded seek if every selected sample has a matching indexed row.
    expected = []
    file_size = source.stat().st_size
    previous_end = 0
    for entry in selected:
        try:
            pos, size = int(entry["pos"]), int(entry["size"])
        except (KeyError, TypeError, ValueError):
            break
        if pos < previous_end or size <= 0 or pos + size > file_size:
            break
        previous_end = pos + size
    else:
        interval = number(first_time - base / 2) + "%" + number((ticks[last - 1] * base) + base)
        try:
            rows = hashes(source, "-read_intervals", interval)
            expected = [row for row in rows if "pts" in row and int(row["pts"]) >= int(selected[0]["pts"])]
        except Cancelled:
            raise
        except TrimError:
            pass
    if not matches_index(selected, expected):
        rows = hashes(source)
        if not matches_index(packets, rows):
            raise TrimError("ProRes 源包索引或原码流无法验证；未保存结果。")
        expected = rows[first:last]
    tolerance = max(base, out_base) * 2
    for src, dst in zip(expected, out_packets):
        relative_pts = int(src["pts"]) * base - first_time
        if src["data_hash"] != dst["data_hash"] or abs(int(dst["pts"]) * out_base - relative_pts) > tolerance:
            raise TrimError("ProRes 原帧或时间校验失败；未保存结果。")
    validate_soundtrack(runner, args, source, final, metadata, result, float(first_time), float(duration))
    return summary


def hevc_packets(runner, path):
    rows = video_packets(runner, path, "pts,dts,pos,size,flags")
    return [(int(p["pts"]), int(p["dts"]), int(p["pos"]), int(p["size"]), p["flags"]) for p in rows]


def hevc_long_packet_table(runner, path, table, unit):
    # Keep the original demuxer and all five fields, including edit-list discard
    # flags. Write its text directly to private scratch and read it line by line.
    runner.run([runner.ffprobe, "-v", "error", "-select_streams", "v:0", "-show_packets",
                "-show_entries", "packet=pts,dts,pos,size,flags:packet_side_data=", "-of", "compact",
                "-o", str(table), str(path)])

    def rows():
        with table.open("rb") as stream:
            for line in stream:
                if not line.strip():
                    continue
                tag, *fields = line.rstrip().split(b"|")
                if tag != b"packet":
                    raise TrimError("无法读取 HEVC 长片的包索引。")
                data = dict(v.split(b"=", 1) for v in fields if b"=" in v)
                yield (int(data[b"pts"]) * unit, int(data[b"dts"]) * unit, int(data[b"pos"]),
                       int(data[b"size"]), data[b"flags"].decode("ascii"))
    return rows


def hevc_window_rows(read, after, first, last):
    visible = [p[0] for p in after if "D" not in p[4]]
    if not visible:
        raise TrimError("HEVC 选区无可见帧。")
    # The shift is first visible source PTS minus first visible output PTS.
    # These conservative bounds cover every possible matching hidden reference
    # and every expected visible PTS, even across a long presentation gap.
    low = math.floor(first) - 1 + min(0, min(p[0] for p in after) - min(visible))
    high = math.ceil(last) + 1 + max(0, max(p[0] for p in after) - min(visible))
    rows, pending, gap = [], set(), None
    previous_dts = None
    next_prune = 1024
    for row in read():
        pts, dts = row[:2]
        if pts < dts or (previous_dts is not None and dts < previous_dts):
            # An irregular clock could repeat an already evicted PTS. The
            # complete source index retains the original global uniqueness check.
            return list(read())
        if pts in pending:
            raise TrimError("HEVC 源帧时间重复，无法唯一核验。")
        pending.add(pts)
        if len(pending) >= next_prune:
            pending = {t for t in pending if t >= dts}
            next_prune = len(pending) + 1024
        previous_dts = dts
        if low <= pts <= high:
            if gap is not None and rows:
                rows.append(gap)  # Keep each decode-order discontinuity observable.
            rows.append(row)
            gap = None
        else:
            gap = row
    return rows


def hevc_recovery_sample(data, length_bytes):
    """HEVC layer-zero BLA/IDR/CRA picture, not merely a container sync flag."""
    offset = 0
    while offset + length_bytes + 2 <= len(data):
        size = int.from_bytes(data[offset:offset + length_bytes], "big")
        offset += length_bytes
        if size < 3 or offset + size > len(data):
            return False
        kind = (data[offset] >> 1) & 63
        if kind < 32:
            return (16 <= kind <= 21 and data[offset] & 0x81 == 0
                    and data[offset + 1] == 1 and bool(data[offset + 2] & 128))
        offset += size
    return False


def hevc_verify_samples(source, final, before, after, start, end, base, length_bytes, track_start=None):
    """Prove selection coverage and exact decode-order payload identity, including preroll."""
    def visible(rows):
        return sorted(p[0] for p in rows if "D" not in p[4])
    # The CLI serializes seconds to nine decimals. Snap only that rounding noise.
    def tick(t):
        scaled = t / base
        return round(scaled) if abs(scaled - round(scaled)) * base <= 0.00000000051 else scaled
    first, last = tick(start), tick(end)
    expected = [t for t in visible(before) if first <= t < last]
    actual = visible(after)
    if not actual or len(actual) != len(expected):
        raise TrimError("HEVC 选区可见帧数不匹配；未保存结果。")
    # A track already running at A may align its first visible frame to zero.
    # An intentionally delayed track must retain its leading silence/blank time.
    anchors = [expected[0] - first]
    if track_start is None or track_start <= start:
        anchors.append(0)
    if min(abs(actual[0] - anchor) for anchor in anchors) > 2:
        raise TrimError("HEVC 视频起点与选区不匹配。")
    shift = expected[0] - actual[0]
    if any(a + shift != b for a, b in zip(actual, expected)):
        raise TrimError("HEVC 选区逐帧时间不匹配；未保存结果。")
    lookup = {p[0]: i for i, p in enumerate(before)}
    if len(lookup) != len(before):
        raise TrimError("HEVC 源帧时间重复，无法唯一核验。")
    previous = recovery = None
    with source.open("rb") as src, final.open("rb") as dst:
        for pts, dts, pos, size, flags in after:
            i = lookup.get(pts + shift)
            if i is None or (previous is not None and i <= previous):
                raise TrimError("HEVC 原视频包顺序校验失败。")
            _, original_dts, original_pos, original_size, original_flags = before[i]
            if (size <= 0 or min(pos, original_pos) < 0 or original_size != size
                    or ("K" in original_flags) != ("K" in flags)):
                raise TrimError("HEVC 原视频包索引校验失败。")
            src.seek(original_pos)
            dst.seek(pos)
            sample = dst.read(size)
            if len(sample) != size or src.read(size) != sample:
                raise TrimError("HEVC 原视频包内容校验失败。")
            # A cut can omit disposable pictures in its first GOP. Compare decoded
            # pixels up through the next recovery picture after the LAST omission.
            if previous is None or i != previous + 1 or original_dts != dts + shift:
                recovery = None
            elif (recovery is None and length_bytes and "K" in flags and "D" not in flags
                  and hevc_recovery_sample(sample, length_bytes)):
                recovery = pts
            previous = i
    return actual, recovery


def decoded_frame_records(runner, path, seek=None, duration=None, count=None, timestamps_only=False):
    options = ["-ss", number(seek)] if seek is not None else []
    options += ["-i", path, "-map", "0:v:0", "-an", "-fps_mode", "passthrough", "-enc_time_base", "1:600000"]
    if duration is not None:
        options += ["-t", number(duration)]
    if count is not None:
        options += ["-frames:v", str(count)]
    codec = ["-c:v", "wrapped_avframe", "-f", "framecrc"] if timestamps_only else ["-f", "framemd5"]
    data = runner.ff(*options, *codec, "-")
    return [(int(parts[2]), parts[-1].strip()) for line in data.splitlines()
            if line and not line.startswith(b"#") for parts in [line.split(b",")]]


def h264_native_helper(explicit):
    if explicit is not None:
        return Path(explicit)
    # A preview opened before the worker update may omit the option. Resolve
    # only its own full application bundle, never a nearby checkout or test host.
    script = Path(__file__).resolve()
    contents = script.parent.parent
    if (script.name != "smart_trim.py" or script.parent.name != "Resources"
            or contents.name != "Contents" or contents.parent.suffix.lower() != ".app"):
        return None
    helper = contents / "MacOS" / "MediaPreview"
    try:
        with (contents / "Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        if (isinstance(info, dict) and info.get("CFBundleIdentifier") == "local.codex.finder-media-preview"
                and info.get("CFBundleExecutable") == "MediaPreview" and info.get("CFBundlePackageType") == "APPL"
                and helper.resolve() == helper):
            return helper
    except (OSError, ValueError, plistlib.InvalidFileException):
        pass
    return None


def mov_header_duration(path):
    """Read the native output's movie clock and duration, skipping media data."""
    with path.open("rb") as file:
        end = os.fstat(file.fileno()).st_size
        for wanted in (b"moov", b"mvhd"):
            for _ in range(4096):
                pos = file.tell()
                if pos + 8 > end:
                    raise TrimError("缺少完整的 MOV 影片头。")
                size = int.from_bytes(file.read(4), "big")
                atom = file.read(4)
                if size == 1:
                    if pos + 16 > end:
                        raise TrimError("MOV 扩展箱头被截断。")
                    extended = file.read(8)
                    if len(extended) != 8:
                        raise TrimError("MOV 扩展箱头被截断。")
                    size = int.from_bytes(extended, "big")
                elif size == 0:
                    size = end - pos
                if pos + size < file.tell() or pos + size > end:
                    raise TrimError("MOV 箱体长度超出边界。")
                if atom == wanted:
                    end = pos + size
                    break
                file.seek(pos + size)
            else:
                raise TrimError("无法验证 MOV 影片头。")
        header = file.read(min(32, end - file.tell()))
        if header and header[0] in (0, 1):
            offset, length = (12, 4) if header[0] == 0 else (20, 8)
            if len(header) >= offset + 4 + length:
                scale = int.from_bytes(header[offset:offset + 4], "big")
                duration = int.from_bytes(header[offset + 4:offset + 4 + length], "big")
                if scale > 0:
                    return Fraction(duration, scale), Fraction(1, scale)
    raise TrimError("无法验证 MOV 影片时钟。")


def trim_h264_native(runner, args, source, final, metadata, video, origin, start, end, first, last, unavailable):
    """Passthrough only for selections the existing H.264 splicer cannot represent."""
    helper = h264_native_helper(getattr(args, "native_helper", None))
    if (not helper or helper.name != "MediaPreview" or not helper.is_file() or not os.access(helper, os.X_OK)
            or metadata["format"].get("format_name", "").split(",")[0] != "mov"
            or video.get("codec_tag_string") != "avc1" or not video.get("extradata_hash")
            or final.suffix.lower() not in (".mov", ".mp4", ".m4v")):
        raise TrimError(unavailable)
    begin, finish = start - origin, end - origin
    # AVAssetExportSession rounds its edit range onto a 600,000 Hz clock.
    # A cut inside a picture can expose one extra native display sample.
    if begin < 0 or end <= start or any((t * 600000).denominator != 1 for t in (begin, finish)):
        raise TrimError("H.264 选区边界无法在原生时钟上精确表达；未保存结果。")
    runner.progress(0.12, "H.264 原码流裁切；按源显示帧对齐选区")
    runner.run([helper, "--cutty-native-trim", str(source), str(final), number(begin), number(finish),
                "mute" if args.mute else "audio"])
    runner.progress(0.62, "核验 H.264 原始包、全部选中画面和音画时间…")
    result = runner.probe(final, "-show_streams", "-show_format", "-show_data_hash", "sha256")
    out = checked_video(result, video, COPY_FIELDS + GEOMETRY_FIELDS + ("codec_tag_string", "extradata_hash"))
    out_base = Fraction(out["time_base"])
    track_length = int(out["duration_ts"]) * out_base
    if (int(out["start_pts"]) != 0 or
            abs(Fraction(result["format"]["duration"]) - (end - start)) > Fraction(1, 1000)):
        raise TrimError("H.264 输出轨道起点或时长与选区不一致。")

    def packet_table(path, stream):
        tick = Fraction(stream["time_base"])
        rows = video_packets(runner, path, "pts,dts,duration,flags,data_hash", "-show_data_hash", "sha256")
        return [(int(p["pts"]) * tick, int(p["dts"]) * tick, p["flags"], p["data_hash"],
                 int(p.get("duration", 0)) * tick) for p in rows]

    original = packet_table(source, video)
    actual = packet_table(final, out)
    source_pts = sorted(p[0] for p in original if "D" not in p[2])
    selected = source_pts[first:last]
    visible = sorted(p[0] for p in actual if "D" not in p[2])
    if (not visible or visible[0] != 0 or len(visible) != last - first
            or [t + start for t in visible] != selected
            or selected != [t for t in source_pts if start <= t < end]):
        raise TrimError("H.264 可见帧数或显示时间与选区不一致。")
    lookup = {packet[0]: i for i, packet in enumerate(original)}
    if len(lookup) != len(original):
        raise TrimError("H.264 源包显示时间重复，无法验证选区。")
    if abs(track_length - (end - start)) > out_base:
        # A movie with audio may retain a coarser movie clock (e.g. 1 kHz)
        # than its video track. Prove that only the edit duration was rounded.
        movie_length, movie_tick = mov_header_duration(final)
        tail = next(p for p in actual if p[0] == visible[-1])
        original_tail = original[lookup[selected[-1]]]
        if (abs(movie_length - (end - start)) > movie_tick / 2
                or abs(track_length - movie_length) > out_base / 2 or track_length <= visible[-1]
                or tail[4] != original_tail[4] or tail[0] + tail[4] != end - start):
            raise TrimError("H.264 末帧或影片时钟与选区不一致。")
    previous = -1
    for pts, dts, flags, payload, _ in actual:
        i = lookup.get(pts + start, -1)
        if i <= previous:
            raise TrimError("H.264 源包时间重复或导出包顺序异常。")
        _, source_dts, source_flags, source_payload, _ = original[i]
        if dts + start != source_dts or payload != source_payload or ("K" in flags) != ("K" in source_flags):
            raise TrimError("H.264 导出视频包或解码时间与原片不一致。")
        previous = i
    # Decode from the source beginning to preserve the ordinal frame oracle
    # and its fail-closed behavior on a damaged prefix or an open GOP.
    expected_hashes = frame_hashes(runner, source, first, last - first)
    decoded = decoded_frame_records(runner, final)
    if ([h.decode("ascii") for _, h in decoded] != expected_hashes or len(decoded) != len(visible)
            or any(abs(Fraction(t, 600000) - p) > Fraction(1, 600000) for (t, _), p in zip(decoded, visible))):
        raise TrimError("H.264 选区逐帧像素或解码后的显示时间不一致。")
    validate_soundtrack(runner, args, source, final, metadata, result, float(start), float(end - start))
    return "H.264 原码流保留 %d/%d 帧；视频未重编码" % (len(visible), len(visible))


def trim_hevc_native(runner, args, source, final, metadata, video, format_start):
    """Use the platform's edit-list passthrough and verify the actual result."""
    if final.suffix.lower() not in (".mov", ".mp4", ".m4v"):
        raise TrimError("HEVC 原码流裁切请保存为 MOV 或 MP4。")
    # An already-open preview may call the updated bundled script using the
    # old argument list. Its matching helper is in the same app on disk.
    helper = (Path(__file__).resolve().parents[1] / "MacOS" / "MediaPreview"
              if args.native_helper is None else Path(args.native_helper))
    if not helper.is_file() or not os.access(helper, os.X_OK):
        raise TrimError("找不到应用的 HEVC 原生裁切组件，请重新安装 AI Video Cutty。")
    runner.progress(0.1, "原码流裁切 HEVC，保留 HDR 信息…")
    runner.run([helper, "--cutty-native-trim", str(source), str(final),
                number(args.start), number(args.end), "mute" if args.mute else "audio"])
    runner.progress(0.65, "核验原视频包、帧时序和音画同步…")
    result = runner.probe(final, "-show_streams", "-show_format", "-show_data", "-show_data_hash", "sha256")
    out = checked_video(result, video, COPY_FIELDS + ("extradata_hash",))
    def side_data(stream, kind):
        return next((s for s in stream.get("side_data_list", []) if s.get("side_data_type") == kind), None)
    for kind in ("DOVI configuration record", "Display Matrix"):
        if side_data(video, kind) != side_data(out, kind):
            raise TrimError("HEVC 导出丢失或改变了 " + kind + "；未保存结果。")
    duration = args.end - args.start
    if abs(float(result["format"]["duration"]) - duration) > 0.05:
        raise TrimError("HEVC 导出时长与选区不一致；未保存结果。")
    base = Fraction(video["time_base"])
    out_base = Fraction(out["time_base"])
    # Rescale both packet tables onto one exact integer clock.
    common = Fraction(1, math.lcm(base.denominator, out_base.denominator))
    def packets(path, clock, stream):
        unit = int(clock / common)
        count = stream.get("nb_frames")
        if not str(count).isdecimal() or int(count) >= 100_000:
            return hevc_long_packet_table(runner, path, final.parent / ("source.packets" if path == source else "cut.packets"), unit)
        return [(p * unit, d * unit, pos, size, flags)
                for p, d, pos, size, flags in hevc_packets(runner, path)]
    origin = Fraction(str(format_start))
    # Read the length prefix width from hvcC before using a recovery
    # picture to terminate pixel comparisons. Other sample descriptions still
    # get the full decoded comparison.
    length_bytes = 0
    if video.get("codec_tag_string") == out.get("codec_tag_string") == "hvc1" and video.get("extradata_hash"):
        config = out.get("extradata", "")
        raw = bytes.fromhex("".join(line.split(": ", 1)[1].split("  ", 1)[0]
                                    for line in config.splitlines() if ": " in line))
        if len(raw) >= 23 and raw[0] == 1:
            length_bytes = 1 + (raw[21] & 3)
    first = origin + Fraction(str(args.start))
    last = origin + Fraction(str(args.end))
    after = packets(final, out_base, out)
    if callable(after):
        after = list(after())
    before = packets(source, base, video)
    if callable(before):
        before = hevc_window_rows(before, after, first / common, last / common)
    times, recovery = hevc_verify_samples(source, final, before, after, first, last, common, length_bytes,
                                         Fraction(video.get("start_time", str(format_start))))
    # After the recovery picture both decoders see identical configuration and
    # contiguous identical access units. Strictly decode every output frame
    # once and verify every presentation timestamp without hashing 4K rasters.
    bound = None if recovery is None else max(0, float((recovery - times[0]) * common)) + 0.1
    actual = decoded_frame_records(runner, final, duration=bound)
    original = decoded_frame_records(runner, source, args.start, count=len(actual))
    if not actual or len(actual) > len(original):
        raise TrimError("HEVC 裁切帧数校验失败；未保存结果。")
    tolerance = float(max(base, out_base)) * 2 + 0.00001
    for (src_time, src_hash), (out_time, out_hash) in zip(original, actual):
        if src_hash != out_hash or abs((src_time - original[0][0] - out_time + actual[0][0]) / 600000) > tolerance:
            raise TrimError("HEVC 边界画面或帧时序校验失败；未保存结果。")
    if bound is not None:
        actual = decoded_frame_records(runner, final, timestamps_only=True)
    if len(actual) != len(times) or any(abs(ts / 600000 - float(t * common)) > tolerance
                                       for (ts, _), t in zip(actual, times)):
        raise TrimError("HEVC 解码帧数或播放时序校验失败；未保存结果。")
    validate_soundtrack(runner, args, source, final, metadata, result, format_start + args.start, duration)
    return "HEVC 原码流保留；视频未重编码"


def hevc_local_movie(path):
    """Only a single unfragmented movie with explicitly local media on every track."""
    with path.open("rb") as media:
        def boxes(start, end):
            result = []
            while start < end and len(result) < 4096:
                media.seek(start)
                head = media.read(8)
                if len(head) != 8:
                    raise ValueError("truncated box")
                size = int.from_bytes(head[:4], "big")
                if size == 1:
                    extended = media.read(8)
                    if len(extended) != 8:
                        raise ValueError("truncated box")
                    size = int.from_bytes(extended, "big")
                elif size == 0:
                    size = end - start
                stop = start + size
                if stop < media.tell() or stop > end:
                    raise ValueError("invalid box")
                result.append((head[4:], media.tell(), stop))
                start = stop
            if start != end:
                raise ValueError("box limit")
            return result

        top = boxes(0, os.fstat(media.fileno()).st_size)
        movie, = [(s, e) for kind, s, e in top if kind == b"moov"]
        if sum(t == b"mdat" for t, _, _ in top) != 1 or any(t == b"moof" for t, _, _ in top):
            return False
        children = boxes(*movie)
        if any(t in (b"rmra", b"rmda", b"rdrf", b"mvex") for t, _, _ in children):
            return False
        tracks = [(s, e) for t, s, e in children if t == b"trak"]
        for region in tracks:
            for tag in (b"mdia", b"minf", b"dinf", b"dref"):
                region, = [(s, e) for t, s, e in boxes(*region) if t == tag]
            media.seek(region[0])
            if region[1] - region[0] != 20:
                return False
            header = media.read(20)
            if (header[:12] != bytes.fromhex("00000000000000010000000c")
                    or header[12:16] not in (b"alis", b"url ") or header[16:] != bytes.fromhex("00000001")):
                return False
        return bool(tracks)


def hevc_loaded_files(executable, log):
    # Inspect the real dyld bind, including transitive and @rpath libraries.
    path = Path(shutil.which(str(executable)) or "").resolve(strict=True)
    if len(log) > 1024 * 1024:
        raise ValueError("loader trace limit")
    libraries = {}
    for line in log.splitlines():
        if line.startswith(b"dyld[") and b"> /" in line:
            image, encoded = line.split(b"> ", 1)
            name = os.fsdecode(encoded)
            if not name.startswith(("/usr/lib/", "/System/")):
                libraries[name] = (image.rsplit(b"<", 1)[-1], file_revision(name))
    if str(path) not in libraries:
        raise ValueError("unknown loader")
    return libraries


def hevc_current_libraries(runner, helper):
    graph = {}
    for tool, option, code in [(runner.ffmpeg, "-version", 0), (runner.ffprobe, "-version", 0),
                               (helper, "--cutty-native-trim", 1)]:
        graph.update(hevc_loaded_files(tool, runner.run([tool, option], dyld_status=code)))
    return graph


def hevc_graph_digest(graph):
    if not graph or "" in graph or any(file_revision(p) != rev for p, (_, rev) in graph.items()):
        raise ValueError("changed toolchain")
    return hashlib.sha256(repr(sorted(graph.items())).encode()).hexdigest()


def hevc_clone(source_fd, target):
    # Never copy a full source for this optimization. On incompatible volumes
    # callers use the existing strict path and retain no additional media.
    directory = os.open(target.parent, os.O_RDONLY)
    try:
        clone = ctypes.CDLL(None, use_errno=True).fclonefileat
        if clone(source_fd, directory, os.fsencode(target.name), 0):
            raise OSError(ctypes.get_errno(), "clone unavailable")
    finally:
        os.close(directory)


def hevc_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as f:
        while block := f.read(2 * 1024 * 1024):
            digest.update(block)
    return digest.hexdigest()


def hevc_window_export(runner, args, source, final, metadata, video, origin, request):
    def strict(path):
        return trim_hevc_native(runner, args, path, final, metadata, video, origin)

    public = getattr(args, "window_hevc_output", None)
    if not public or not getattr(args, "window_frame_index", False) or not args.native_helper:
        return strict(source), None
    public, staging = Path(public), Path(args.destination)
    try:
        fd = os.fstat(0)
        private = staging.parent.lstat()
        capable = (stat.S_ISREG(fd.st_mode) and not fd.st_nlink and fd.st_uid == os.geteuid()
                   and stat.S_ISDIR(private.st_mode) and private.st_uid == os.geteuid() and not private.st_mode & 0o077
                   and public.is_absolute() and public.name == staging.name and public.parent == staging.parent.parent
                   and staging.parent.name.startswith(".cutty-export-"))
    except OSError:
        capable = False
    if not capable:
        return strict(source), None
    # A successful out-of-range selection evicts the previous receipt.
    try:
        if (args.end - args.start < 15 or source.stat().st_size > 512 * 1024**2
                or video["width"] * video["height"] < 1280 * 720
                or sys.platform != "darwin" or any(k.startswith("DYLD_") for k in os.environ)
                or source.suffix.lower() not in (".mov", ".mp4", ".m4v")
                or final.suffix.lower() not in (".mov", ".mp4", ".m4v")):
            raise ValueError("outside replay limits")
        folder = final.parent / "input"
        folder.mkdir(mode=0o700)
        snapshot = folder / source.name
        with source.open("rb") as original:
            revision = file_revision(original.fileno())
            hevc_clone(original.fileno(), snapshot)
        if not hevc_local_movie(snapshot):
            raise ValueError("external or unsupported media references")
        tools = [Path(__file__).resolve(strict=True), Path(sys.executable).resolve(strict=True)]
        tools.extend(Path(shutil.which(str(t)) or "").resolve(strict=True)
                     for t in (runner.ffmpeg, runner.ffprobe, args.native_helper))
        identity = (4, str(source), revision, hevc_digest(snapshot), request, final.suffix.lower(),
                    os.uname().version, sys.version, [(str(t), file_revision(t)) for t in tools])
        key = hashlib.sha256(repr(identity).encode()).hexdigest()
    except Cancelled:
        raise
    except (OSError, ValueError, AttributeError, TrimError):
        return strict(source), b""

    summary = None
    try:
        if 36 < fd.st_size <= 65536:
            saved = os.pread(0, fd.st_size, 0)
            if saved[:4] == b"HVC1" and hashlib.sha256(saved[36:]).digest() == saved[4:36]:
                old_key, sealed_graph, old_path, old_identity, old_digest = json.loads(saved[36:])
                if old_key == key:
                    graph = hevc_current_libraries(runner, args.native_helper)
                    if hevc_graph_digest(graph) != sealed_graph:
                        raise ValueError("different decoder")
                    previous = os.open(old_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                    try:
                        # The outer GUI rename preserves inode, size and mtime.
                        # A cancelled/unpublished attempt cannot satisfy this check.
                        if stat.S_ISREG(os.fstat(previous).st_mode) and list(file_revision(previous)[:4]) == old_identity:
                            hevc_clone(previous, final)
                    finally:
                        os.close(previous)
                    if final.exists() and hevc_digest(final) == old_digest:
                        summary = "HEVC 已复用上次逐帧校验的相同导出"
    except Cancelled:
        raise
    except (OSError, TypeError, ValueError, TrimError):
        pass
    reused = summary is not None
    if not reused:
        final.unlink(missing_ok=True)
        # Bind the receipt's bytes to the actual decoder input, even if the
        # user changes the original directory entry between probes.
        pinned = runner.probe(snapshot, "-show_streams", "-show_format", "-show_data_hash", "sha256")
        if (pinned["streams"] != metadata["streams"] or any(pinned["format"].get(k) != metadata["format"].get(k)
                for k in ("format_name", "start_time", "duration"))):
            raise TrimError("核验期间源文件发生变化。")
        # Collect loaded non-system images during the real strict check, without
        # launching a second set of tools on a first-time or changed selection.
        graph = runner.hevc_graph = {}
        try:
            summary = strict(snapshot)
        finally:
            runner.hevc_graph = None
        try:
            old_digest = hevc_digest(final)
        except OSError:
            return summary, b""
    try:
        if revision != file_revision(source):
            raise ValueError("changed source")
        body = json.dumps([key, hevc_graph_digest(graph), str(public), file_revision(final)[:4], old_digest],
                          separators=(",", ":")).encode()
        return summary, b"HVC1" + hashlib.sha256(body).digest() + body
    except Cancelled:
        raise
    except (OSError, ValueError, TrimError):
        if reused:
            final.unlink()
            return strict(source), b""
        return summary, b""


def trim(args):
    source = Path(args.source).resolve(strict=True)
    source_revision = file_revision(source)
    if not source.is_file():
        raise TrimError("源路径不是本地文件。")
    destination = Path(args.destination).absolute()
    if destination.exists() or source == destination.resolve():
        raise TrimError("目标已存在或与原片相同，拒绝覆盖。")
    if not math.isfinite(args.start) or args.start < 0 or not math.isfinite(args.end) or args.end <= args.start:
        raise TrimError("A/B 时间范围无效。")
    exact_request = (float(args.start).hex(), float(args.end).hex(), args.full, args.mute)
    runner = Runner(args.ffmpeg, args.ffprobe, args.end - args.start)
    signal.signal(signal.SIGTERM, runner.cancel)
    signal.signal(signal.SIGINT, runner.cancel)
    runner.progress(0, "分析原码流和关键帧…")
    metadata = runner.probe(source, "-show_streams", "-show_format", "-show_data_hash", "sha256")
    videos = [s for s in metadata["streams"] if s["codec_type"] == "video"]
    if len(videos) != 1 or videos[0].get("disposition", {}).get("attached_pic"):
        raise TrimError("保留原码流模式目前要求源文件只有一条视频轨。")
    video = videos[0]
    format_start = float(metadata["format"].get("start_time", 0))
    video_start = float(video.get("start_time", format_start))
    seek_origin = video_start - format_start
    video_end = seek_origin + float(video.get("duration", metadata["format"]["duration"]))
    asset_end = max(video_end, float(metadata["format"]["duration"]))
    if args.full:
        args.start, args.end = 0, asset_end
        runner.total = asset_end
    full = args.start == 0 and args.end >= asset_end - 0.000001
    args.end = min(args.end, asset_end)
    with tempfile.TemporaryDirectory(prefix=".cutty-smart-", dir=destination.parent) as directory:
        work = Path(directory)
        final = work / ("checked" + destination.suffix)
        mp4 = destination.suffix.lower() in (".mp4", ".m4v", ".mov")
        mux_options = ["-movflags", "+faststart"] if mp4 else []
        window_receipt = None
        if video["codec_name"] == "hevc":
            summary, window_receipt = hevc_window_export(runner, args, source, final, metadata, video, format_start, exact_request)
        elif full:
            runner.progress(0.1, "整段原码流直拷贝：视频和音频不重编码")
            # Preserve sub-millisecond track offsets in the MOV edit list.
            movie_clock = ["-movie_timescale", "1000000"] if mp4 else []
            runner.ff("-i", source, "-map", "0:v:0", *([] if args.mute else ["-map", "0:a?"]), "-map_metadata", "0",
                      "-c", "copy", *mux_options, *movie_clock, "-n", final)
            # Verify compressed packet payloads, independent of container metadata.
            entries = "packet=stream_index,pts_time,data_hash"
            before = runner.probe(source, "-show_packets", "-show_data_hash", "sha256", "-show_entries", entries)["packets"]
            after = runner.probe(final, "-show_packets", "-show_data_hash", "sha256", "-show_entries", entries)["packets"]
            selected = [video["index"]]
            if not args.mute:
                selected.extend(s["index"] for s in metadata["streams"] if s["codec_type"] == "audio")
            output_streams = runner.probe(final, "-show_streams")["streams"]
            if [s["codec_type"] for s in output_streams] != ["video"] + ["audio"] * (len(selected) - 1):
                raise TrimError("整段直拷贝的轨道布局发生变化。")
            verify_full_packets(before, after, selected, [float(Fraction(s["time_base"])) for s in output_streams], format_start)
            summary = "整段原码流保留；未重编码"
        elif video["codec_name"] == "prores":
            summary = trim_prores_copy(runner, args, source, final, metadata, video, format_start, video_start, mux_options)
        else:
            if video["codec_name"] != "h264" or video.get("pix_fmt") != "yuv420p":
                raise TrimError("当前智能裁切支持 HEVC、ProRes 原码流复制和 H.264 8-bit 4:2:0 边界拼接；此编码未通过支持检查，未进行整段压缩。")
            fps = Fraction(video.get("avg_frame_rate", "0/1"))
            if fps <= 0:
                raise TrimError("无法确定素材帧率；未进行整段压缩。")
            if any(float(item.get("rotation", 0)) != 0 for item in video.get("side_data_list", [])):
                raise TrimError("带旋转元数据的素材暂不进行边界拼接；未进行整段压缩。")
            keys = constant_rate_keys(runner, source, video, fps)
            need_native = False
            if keys is not None:
                total_frames = int(video["nb_frames"])
                start = max(0, min(total_frames, math.ceil((args.start - seek_origin) * fps - 0.00001)))
                end = max(start, min(total_frames, math.ceil((args.end - seek_origin) * fps - 0.00001)))
                if end <= start:
                    raise TrimError("A/B 范围内没有完整视频帧。")
                # A very short encoded head cannot carry the B-frame reorder
                # delay of the copied GOP. Consume one more GOP at the head
                # instead of emitting backwards decode timestamps at the join.
                reorder_delay = int(video.get("has_b_frames", 0))
                first_copy_key = next((k for k in keys if start <= k < end), None)
                partition_keys = keys
                if first_copy_key is not None and 0 < first_copy_key - start <= reorder_delay:
                    partition_keys = [k for k in keys if k != first_copy_key]
                    need_native = not any(start < k < end for k in partition_keys)
            if keys is None:
                summary = trim_variable_boundary(runner, args, source, final, metadata, video,
                                                 format_start, video_start, mux_options, mp4)
            elif need_native:
                track_origin = int(video["start_pts"]) * Fraction(video["time_base"])
                summary = trim_h264_native(runner, args, source, final, metadata, video, Fraction(str(format_start)),
                                           track_origin + start / fps, track_origin + end / fps, start, end,
                                           "裁切起点与关键帧过近，暂无法安全保留后续码流；未进行整段压缩。")
            else:
                pieces = split_segments(start, end, partition_keys, total_frames)
                # A partial last GOP can sometimes still be copied exactly (e.g.
                # no forward references cross B). Prove it rather than always
                # recoding the tail or trusting a packet-count-only trim.
                copy_start = next((k for k in partition_keys if k >= start), end)
                tail_candidate = work / "copy-candidate.ts"
                copy_candidate_valid = False
                if copy_start < end and not any(mode == "copy" and b == end for mode, a, b in pieces):
                    try:
                        write_h264_segment(runner, source, tail_candidate, copy_start, end, fps, seek_origin, COPY_H264)
                        copy_candidate_valid = frame_hashes(runner, tail_candidate) == frame_hashes(runner, source, copy_start, end - copy_start)
                    except Cancelled:
                        raise
                    except TrimError:
                        copy_candidate_valid = False
                    if copy_candidate_valid:
                        pieces = ([] if start == copy_start else [("encode", start, copy_start)]) + [("copy", copy_start, end)]
                copied = sum(b - a for mode, a, b in pieces if mode == "copy")
                summary = "原码流保留 %d/%d 帧；边界重编码 %d 帧" % (copied, end - start, end - start - copied)
                if not copied:
                    summary += "（所选区间没有可直接复制的完整帧组）"
                runner.progress(0.12, summary)
                paths = []
                for index, (mode, first, last) in enumerate(pieces):
                    part = work / ("part-%d.ts" % index)
                    if mode == "copy" and copy_candidate_valid:
                        part = tail_candidate
                    else:
                        codec = COPY_H264
                        if mode == "encode":
                            codec = h264_boundary_codec(video) + [
                                "-bf", str(reorder_delay if reorder_delay < 2 else 3),
                                "-x264-params", "open-gop=0:repeat-headers=1", "-fps_mode", "passthrough"]
                        write_h264_segment(runner, source, part, first, last, fps, seek_origin, codec)
                    paths.append(part)
                    runner.progress(0.15 + 0.4 * (index + 1) / len(pieces))
                listing = work / "concat.txt"
                # Internal names only: source and destination names never enter this grammar.
                listing.write_text("ffconcat version 1.0\n" + "".join(
                    "file '%s'\nduration %s\n" % (p.name, number(Fraction(b - a, 1) / fps))
                    for p, (_, a, b) in zip(paths, pieces)), encoding="utf-8")
                duration = float(Fraction(end - start, 1) / fps)
                if end == total_frames and not args.mute:
                    duration = max(duration, args.end - seek_origin - float(Fraction(start, 1) / fps))
                length = number(duration)
                # Keep the macOS-compatible avc1 sample entry. Each TS segment
                # repeats its SPS/PPS at the join; native AVFoundation decoding is
                # covered by the Swift integration test (avc3 is not accepted here).
                runner.ff("-f", "concat", "-safe", "1", "-i", listing,
                          "-ss", number(seek_origin + Fraction(start, 1) / fps), "-i", source,
                          "-map", "0:v:0", *([] if args.mute else ["-map", "1:a?"]), "-map_metadata", "1", "-map_chapters", "-1",
                          "-t", length, "-c", "copy", *(["-tag:v", "avc1"] if mp4 else []), *mux_options, "-n", final)
                runner.progress(0.62, "验证拼接、帧数和原码流保留区…")
                final_metadata = validate_frames(runner, source, final, video, start, end, pieces, fps)
                validate_soundtrack(runner, args, source, final, metadata, final_metadata,
                                    video_start + float(Fraction(start, 1) / fps), float(length))
        if args.mute:
            summary += "；静音导出"
        runner.progress(0.98, summary + "；校验通过")
        # Atomic no-replace publication on the same filesystem. Never overwrite a race winner.
        # The successful link commits the export. Defer cancellation across the
        # syscall so an already-published output is always reported as success.
        previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGINT})
        try:
            if file_revision(args.source) != source_revision:
                raise TrimError("导出期间源文件发生变化，请重新打开素材后导出。")
            os.link(final, destination)
            runner.published = True
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)
        if window_receipt is not None:
            try:
                os.ftruncate(0, 0)
                os.pwrite(0, window_receipt, 0)
            except OSError:
                pass  # Optional window state cannot undo a completed export.
        print("progress=end", flush=True)
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ffmpeg", required=True)
    parser.add_argument("--ffprobe", required=True)
    parser.add_argument("--source", required=True)
    parser.add_argument("--destination", required=True)
    parser.add_argument("--start", type=float, required=True)
    parser.add_argument("--end", type=float, required=True)
    parser.add_argument("--full", action="store_true", help="export the complete asset using its measured duration")
    parser.add_argument("--mute", action="store_true", help="omit all audio streams")
    parser.add_argument("--window-hevc-output", help=argparse.SUPPRESS)
    parser.add_argument("--window-frame-index", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--native-helper", help="application executable for native H.264 and HEVC passthrough")
    parser.add_argument("--prores-index-helper", help=argparse.SUPPRESS)
    try:
        trim(parser.parse_args())
    except (TrimError, OSError, ValueError, KeyError, StopIteration) as error:
        print("保留原码流导出失败：" + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
