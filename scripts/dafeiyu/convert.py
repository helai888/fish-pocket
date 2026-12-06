#!/usr/bin/env python3
"""Convert dsh-pet's WebM animation clips into transparent animated WebPs for Fish Pocket.

Source clips: PC2005-cloud/dsh-pet, dsh-pet/assets/webm/*.webm (640x360, 24fps, black
background, no alpha). Pipeline per clip:
  ffmpeg: hqdn3d denoise -> colorkey black -> per-clip alpha-bbox crop -> 8fps -> scale
  PIL:    alpha cleanup (snap faint ghosts), pad to the shared 288x336 canvas
          (bottom-centred), encode animated WebP (quality 55, minimize_size).

The pool assignment mirrors dsh-pet's own config (dsh-pet/assets/config.jsonc,
`animations`): idle / turn / drag / clicks / impacts / moves / categories / events /
sleep / baifan. Fish has no balance or free-roam signal, so balance, whisper, moves
and baifan clips join the random pool; every one of the 115 clips is kept.

Usage: python3 convert.py --webm-dir DIR --out-dir DIR [--bbox bbox.json]
Without --bbox, per-clip boxes are sampled with ffmpeg (slow but self-contained).
"""
import argparse, glob, json, os, subprocess, sys, tempfile
import numpy as np
from PIL import Image

CANVAS_W, CANVAS_H = 288, 336
FPS = 8
FRAME_MS = 1000 // FPS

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

def sample_bbox(path, dur):
    box = None
    with tempfile.TemporaryDirectory() as td:
        png = os.path.join(td, "f.png")
        for frac in (0.05, 0.25, 0.45, 0.65, 0.85):
            subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{dur * frac:.2f}", "-i", path,
                            "-frames:v", "1", "-vf",
                            "colorkey=0x000000:0.15:0.06,format=rgba", "-y", png],
                           capture_output=True)
            if not os.path.exists(png):
                continue
            b = Image.open(png).getchannel("A").getbbox()
            if b:
                box = b if box is None else (min(box[0], b[0]), min(box[1], b[1]),
                                              max(box[2], b[2]), max(box[3], b[3]))
    return box

def convert_clip(webm_path, box, out_path):
    x0, y0, x1, y1 = box
    # small breathing room, clamped to the 640x360 frame, even-aligned for the scaler
    x0 = max(0, x0 - 6); y0 = max(0, y0 - 6); x1 = min(640, x1 + 6); y1 = min(360, y1 + 6)
    bw, bh = x1 - x0, y1 - y0
    scale = min(CANVAS_W / bw, CANVAS_H / bh)
    nw = max(2, int(bw * scale) // 2 * 2)
    nh = max(2, int(bh * scale) // 2 * 2)
    vf = (f"hqdn3d=2:2:8:8,colorkey=0x000000:0.15:0.06,"
          f"crop={bw}:{bh}:{x0}:{y0},fps={FPS},scale={nw}:{nh}:flags=lanczos,format=rgba")
    with tempfile.TemporaryDirectory() as td:
        subprocess.run(["ffmpeg", "-v", "error", "-i", webm_path, "-vf", vf,
                        os.path.join(td, "f%03d.png")], check=True)
        paths = sorted(glob.glob(os.path.join(td, "f*.png")))
        frames = []
        for p in paths:
            a = np.array(Image.open(p).convert("RGBA")).astype(np.int16)
            a[..., 3] = np.clip((a[..., 3] - 40) * 1.4, 0, 255)
            frame = Image.fromarray(a.astype(np.uint8), "RGBA")
            canvas = Image.new("RGBA", (CANVAS_W, CANVAS_H), (0, 0, 0, 0))
            canvas.paste(frame, ((CANVAS_W - nw) // 2, CANVAS_H - nh))
            frames.append(canvas)
    if len(frames) < 2:
        raise RuntimeError(f"too few frames for {webm_path}")
    frames[0].save(out_path, save_all=True, append_images=frames[1:], duration=FRAME_MS,
                   loop=0, lossless=False, quality=55, method=4, minimize_size=True)
    return frames

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--webm-dir", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--bbox", default=None, help="bbox.json from compute pass (optional)")
    args = ap.parse_args()
    os.makedirs(args.out_dir, exist_ok=True)

    known = {}
    if args.bbox and os.path.exists(args.bbox):
        data = json.load(open(args.bbox))
        known = {k: v for k, v in data.get("per_clip", {}).items()}
        durations = data.get("durations", {})
    else:
        durations = {}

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
    print(f"clips: {len(all_names)} (pools cover all)")

    counters = {}
    manifest = {"canvas": {"width": CANVAS_W, "height": CANVAS_H}, "clips": []}
    total = 0
    poster = None
    for name in sorted(all_names):
        pool = name2pool[name]
        counters[pool] = counters.get(pool, 0) + 1
        slug = f"{pool}-{counters[pool]:02d}.webp" if pool != "random" else f"random-{counters[pool]:03d}.webp"
        webm_path = os.path.join(args.webm_dir, name + ".webm")
        dur = durations.get(name + ".webm") or probe_duration(webm_path)
        box = known.get(name + ".webm")
        if not box:
            box = sample_bbox(webm_path, dur)
        frames = convert_clip(webm_path, box, os.path.join(args.out_dir, slug))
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
