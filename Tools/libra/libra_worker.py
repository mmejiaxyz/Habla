"""Long-running Libra TTS worker for Habla (Mac, Apple silicon).

Protocol (JSON lines):
  stdout on start: {"ready": true, "voices": [...]}
  stdin request:   {"batch": [{"text": str, "voice": str, "lang": str, "style": str?, "pace": str?, "out": path}, ...]}
  stdout reply:    {"ok": true, "sample_rate": int, "results": [{"ok": true, "samples": int} | {"ok": false, "error": str}]}
                   (raw float32 mono written to each `out`)
                   {"ok": false, "error": str}
Sentences are voiced together in one batch on the GPU (several times faster than one by one),
each planned the way LibraTTS.synthesize(text, voice, lang, style, pace) plans it (seed 0). Batching changes the
GPU arithmetic a little, so a sentence's take depends on its batch; Habla caches the take it got.
"""
import argparse, json, sys, traceback

proto = sys.stdout
sys.stdout = sys.stderr  # keep library logging off the protocol channel


def send(obj):
    proto.write(json.dumps(obj) + "\n")
    proto.flush()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    args = ap.parse_args()

    import numpy as np
    from libra_tts import LibraTTS
    from libra_tts.api import end_run_on
    from libra_tts.prompt import build_prompt

    tts = LibraTTS(model=args.model, backend="mlx")
    cfg, sr = tts.cfg, tts.sample_rate
    pause = np.zeros(int(0.3 * sr), np.float32)   # LibraTTS.synthesize's gap between utterances

    def plan(req):
        """The utterances of one sentence, as LibraTTS.synthesize makes them (seed 0)."""
        lang, voice = req.get("lang", "en"), req.get("voice") or cfg.default_voice
        instruction = cfg.style_text(req.get("style"), req.get("pace"))   # e.g. "measured documentary narration, quickly"
        style_ids = tts.tok.encode_style(instruction) if instruction else None
        utts = tts.front.utterances(req["text"], lang)
        out = []
        for i, u in enumerate(utts):
            prompt = build_prompt(cfg, tts.front.encode(u, lang), voice, lang, style_ids)
            est = len(u) / cfg.language(lang)["chars_per_second"] * cfg.frame_rate
            out.append((prompt, (7919 * i) & 0x7FFFFFFF, min(cfg.max_frames, int(est * 2.5) + 75), est))
        return out

    def voice_batch(reqs):
        plans = [plan(r) for r in reqs]
        flat = [u for p in plans for u in p]
        codes = []
        for i in range(0, len(flat), tts.batch_size):
            chunk = flat[i:i + tts.batch_size]
            codes += tts.backend.generate([u[0] for u in chunk], [u[1] for u in chunk], [u[2] for u in chunk], cfg.sampling)
        results, k = [], 0
        for req, p in zip(reqs, plans):
            parts = []
            for u in p:
                parts += [end_run_on(tts.backend.decode(codes[k]), u[3], sr, cfg.frame_rate), pause]
                k += 1
            audio = np.concatenate(parts[:-1]) if parts else np.zeros(0, np.float32)
            np.asarray(audio, dtype=np.float32).tofile(req["out"])
            results.append({"ok": True, "samples": int(len(audio))})
        return results

    send({"ready": True, "voices": list(cfg.voices)})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            reqs = json.loads(line)["batch"]
            try:
                results = voice_batch(reqs)
            except Exception:
                traceback.print_exc()
                # One bad sentence must not sink the others: voice them one at a time.
                results = []
                for r in reqs:
                    try:
                        results += voice_batch([r])
                    except Exception as e:
                        traceback.print_exc()   # stderr → worker.log, for diagnosis
                        results.append({"ok": False, "error": f"{type(e).__name__}: {e}"})
            send({"ok": True, "sample_rate": int(sr), "results": results})
        except Exception as e:  # report and keep serving
            traceback.print_exc()
            send({"ok": False, "error": f"{type(e).__name__}: {e}"})


if __name__ == "__main__":
    main()
