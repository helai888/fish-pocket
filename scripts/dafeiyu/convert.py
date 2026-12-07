#!/usr/bin/env python3
"""Convert dsh-pet's WebM animation clips into transparent animated WebPs for Fish Pocket.

Source clips: PC2005-cloud/dsh-pet, dsh-pet/assets/webm/*.webm (640x360, 24fps).
These files are VP9 **with a real alpha channel** (the bitstream carries
`ALPHA_MODE=1`; the author hand-matted the character). The alpha is only exposed
when ffmpeg decodes through libvpx — the native VP9 decoder silently drops it
and yields an opaque black background. So every decode here pins
`-c:v libvpx-vp9`. Do NOT reintroduce colorkey/chromakey workarounds: they were
a workaround for the dropped alpha and leave a black fringe on the edges.

Pipeline per clip:
  ffmpeg (libvpx-vp9): decode -> fps resample -> RGBA PNG frames
  PIL:    clear the matte noise floor (the source matte has an alpha=1 wash
          over the background; alpha <= 8 is snapped to 0, everything above is
          kept bit-exact), per-clip union alpha-bbox crop, scale, pad to the
          shared 288x336 canvas (bottom-centred), encode animated WebP
          (quality 55, minimize_size).

The pool assignment mirrors dsh-pet's own config (dsh-pet/assets/config.jsonc,
`animations`): idle / turn / drag / clicks / impacts / moves / categories / events /
sleep / baifan. Fish has no balance or free-roam signal, so balance, whisper, moves
and baifan clips join the random pool; every one of the 115 clips is kept.

Usage: python3 convert.py --webm-dir DIR --out-dir DIR [--fps 12]
"""
import argparse, glob, json, os, subprocess, sys, tempfile
import numpy as np
from PIL import Image

CANVAS_W, CANVAS_H = 288, 336
DEFAULT_FPS = 12
MATTE_FLOOR = 8      # source matte noise: alpha <= this is background wash
BBOX_THRESHOLD = 16  # alpha above this counts toward the union bounding box

POOLS = {
    "idle":        ["待机呼吸休闲"],
    "turn":        ["东张西望"],
    "drag":        ["被鼠标拖拽悬空反馈"],
    "clicks":      ["点击回应-开心跃动", "点击回应-害羞惊讶", "点击回应-傲娇生气",
                    "点击回应-挠痒咯咯笑", "点击回应-元气挥手"],
    "impacts":     ["碰撞回应-眩晕扶额"],
    "workThinking": ["工作状态-思考冒泡"],
    "workWorking":  ["工作状态-忙碌点按"],
    "workResult":   ["工作状态-清点归档"],
    "workWaiting":  ["工作状态-原地踱步张望"],
    "workSuccess":  ["工作状态-雀跃庆祝"],
    "workError":    ["工作状态-垂头叹气冒汗"],
    "sleepStart":   ["睡觉-开始"],
    "sleepLoop":    ["睡觉-循环"],
    "sleepEnd":     ["睡觉-起来"],
    "random": [
        # dsh-pet random categories: 小动作 / 玩耍 / 吃什么 / 时节 / 文字
        "悠闲哼歌", "超大伸懒腰", "原地敲击桌面互动", "原地重力下蹲压缩", "哈欠连天",
        "原地小憩沉眠", "女仆屈膝礼仪", "被吓一跳", "小幅度原地360度旋转展示",
        "偷吃零食被抓住", "用鲸鱼尾巴拍打地面", "打瞌睡被惊醒", "照镜子", "整体换装试色",
        "轻快记录", "写代码", "摇扇纳凉", "晨间刷牙",
        "原地专心玩魔方", "原地蹲下玩玩具汽车", "鲸鱼吐泡泡特效", "原地跳跃抓碎头顶物品",
        "玩游戏气急败坏", "玩水枪", "小提琴演奏", "蓝鲸现世", "优雅女仆舞", "轻快摇摆舞",
        "可爱宅舞", "吹气球", "动物环绕", "放风筝", "拆礼物", "变鸽子", "扑克魔术",
        "抽陀螺", "吹笛子", "蝴蝶蜜蜂环绕头顶开花", "撸猫", "凭空生花", "骑木马",
        "三球抛接", "踢毽子", "下五子棋", "荡秋千",
        "吃白饭", "大口吃零食", "吃Token", "吃早餐", "吃午餐", "吃晚餐", "吃冰淇淋融化",
        "吃大闸蟹", "吃糖葫芦", "吃长寿面", "吃西瓜", "涮火锅",
        "被落叶淹没", "中秋赏月吃月饼", "堆雪人", "放烟花", "吃粽子", "吃年糕", "吃青团",
        "吃腊八粥", "吃重阳糕", "收红包", "写福字", "穿针乞巧", "舞狮头", "讨糖南瓜灯",
        "插茱萸赏菊", "放河灯", "萌化小幽灵", "装点圣诞树", "放孔明灯", "吃汤圆", "吃饺子",
        "是啊，吃什么", "深度思考碎碎念",
        # moves (no free-roam on iOS) + baifan game + whisper + balance events
        "螃蟹走路", "原地漂浮踏步", "原地左转奔跑",
        "开心小跑", "侧身急躁跑", "期待开饭", "吃饭·碗饭", "吃饭团",
        "碎碎念-擦桌碎碎念", "碎碎念-发呆碎碎念", "碎碎念-对屏碎碎念",
        "余额-钱袋满溢", "余额-金袋叮当", "余额-钱袋如常", "余额-数金皱眉",
        "余额-袋空如洗", "余额-分文不剩",
    ],
}

def probe_duration(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                          "-of", "csv=p=0", path], capture_output=True, text=True)
    try:
        return float(out.stdout.strip())
    except Exception:
        return 10.0

def decode_frames(webm_path, fps, td):
    """Decode via libvpx (mandatory: the native VP9 decoder drops the alpha
    channel) and return the list of RGBA frame paths at the target fps."""
    subprocess.run(["ffmpeg", "-v", "error", "-c:v", "libvpx-vp9", "-i", webm_path,
                    "-vf", f"fps={fps},format=rgba",
                    os.path.join(td, "f%04d.png")], check=True)
    return sorted(glob.glob(os.path.join(td, "f*.png")))

def convert_clip(webm_path, fps, out_path):
    frame_ms = round(1000 / fps)
    with tempfile.TemporaryDirectory() as td:
        paths = decode_frames(webm_path, fps, td)
        if len(paths) < 2:
            raise RuntimeError(f"too few frames for {webm_path}")
        raw = []
        box = None
        for p in paths:
            a = np.array(Image.open(p).convert("RGBA"))
            a[..., 3] = np.where(a[..., 3] <= MATTE_FLOOR, 0, a[..., 3])
            raw.append(a)
            ys, xs = np.where(a[..., 3] > BBOX_THRESHOLD)
            if len(xs):
                b = (int(xs.min()), int(ys.min()), int(xs.max()) + 1, int(ys.max()) + 1)
                box = b if box is None else (min(box[0], b[0]), min(box[1], b[1]),
                                              max(box[2], b[2]), max(box[3], b[3]))
        if box is None:
            raise RuntimeError(f"no visible pixels in {webm_path}")
        x0, y0, x1, y1 = box
        # small breathing room, clamped to the 640x360 frame, even-aligned for the scaler
        x0 = max(0, x0 - 6); y0 = max(0, y0 - 6); x1 = min(640, x1 + 6); y1 = min(360, y1 + 6)
        bw, bh = x1 - x0, y1 - y0
        scale = min(CANVAS_W / bw, CANVAS_H / bh)
        nw = max(2, int(bw * scale) // 2 * 2)
        nh = max(2, int(bh * scale) // 2 * 2)
        frames = []
        for a in raw:
            frame = Image.fromarray(a, "RGBA").crop((x0, y0, x1, y1)) \
                        .resize((nw, nh), Image.LANCZOS)
            canvas = Image.new("RGBA", (CANVAS_W, CANVAS_H), (0, 0, 0, 0))
            canvas.paste(frame, ((CANVAS_W - nw) // 2, CANVAS_H - nh))
            frames.append(canvas)
    frames[0].save(out_path, save_all=True, append_images=frames[1:], duration=frame_ms,
                   loop=0, lossless=False, quality=55, method=4, minimize_size=True)
    return frames

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--webm-dir", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--fps", type=int, default=DEFAULT_FPS)
    args = ap.parse_args()
    os.makedirs(args.out_dir, exist_ok=True)

    name2pool = {}
    for pool, names in POOLS.items():
        for n in names:
            name2pool[n] = pool
    all_names = [os.path.splitext(os.path.basename(p))[0]
                 for p in glob.glob(os.path.join(args.webm_dir, "*.webm"))]
    missing = [n for n in name2pool if n not in all_names]
    extra = [n for n in all_names if n not in name2pool]
    if missing or extra:
        print("MISSING:", missing, file=sys.stderr)
        print("EXTRA:", extra, file=sys.stderr)
        return 1
    print(f"clips: {len(all_names)} (pools cover all), fps={args.fps}")

    counters = {}
    manifest = {"canvas": {"width": CANVAS_W, "height": CANVAS_H}, "clips": []}
    total = 0
    poster = None
    for name in sorted(all_names):
        pool = name2pool[name]
        counters[pool] = counters.get(pool, 0) + 1
        slug = f"{pool}-{counters[pool]:02d}.webp" if pool != "random" else f"random-{counters[pool]:03d}.webp"
        webm_path = os.path.join(args.webm_dir, name + ".webm")
        dur = probe_duration(webm_path)
        frames = convert_clip(webm_path, args.fps, os.path.join(args.out_dir, slug))
        size = os.path.getsize(os.path.join(args.out_dir, slug))
        total += size
        manifest["clips"].append({"file": slug, "name": name, "pool": pool,
                                  "duration": round(dur, 2)})
        if pool == "idle" and poster is None:
            poster = frames[len(frames) // 4]
        print(f"{slug:18s} {name:14s} {size/1024:8.0f} KiB", flush=True)
    if poster is not None:
        poster.save(os.path.join(args.out_dir, "poster.png"))
    with open(os.path.join(args.out_dir, "clips.json"), "w") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=1)
    print(f"TOTAL: {total/1048576:.1f} MiB across {len(manifest['clips'])} clips")
    return 0

if __name__ == "__main__":
    sys.exit(main())
