"""Rebuild the optical metrics and manuscript figures from the three formal runs."""
import csv
import math
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.colors import LogNorm
import numpy as np
from scipy.io import loadmat


ROOT = Path(__file__).resolve().parent
RUNS = ROOT / "runs/campaign_live"
OUT = ROOT / "runs/campaign_eye"
FIG = ROOT.parent / "paper/neural-vlc/figures"
COUNTS_PER_AU = 64.0  # One half of the signed-byte one-sided full scale.
SESSIONS = ("campaign_s01_20261123_131914", "campaign_s02_20261123_134508",
            "campaign_s03_20261123_135433")


def levels(values):
    """Two-means split and sample SD, following eye_diagram_exp.m:levelStats."""
    threshold = values.mean()
    for _ in range(100):
        high = values > threshold
        lo, hi = values[~high], values[high]
        new = (lo.mean() + hi.mean()) / 2
        if np.array_equal(values > new, high):
            break
        threshold = new
    opening = hi.mean() - lo.mean()
    q = opening / (lo.std(ddof=1) + hi.std(ddof=1))
    return opening, q, lo, hi


def read_capture(path):
    d = loadmat(path, simplify_cells=True)
    sync = d["sync_info"]
    assert sync["accepted"] and d["status"] == "ok"
    assert d["rx_sample_rate"] == d["tx_sample_rate"] == 10_000_000
    assert d["sps"] == 10 and d["bit_rate"] == 1_000_000
    raw, tx = (np.asarray(d[k], dtype=float) for k in ("rx_raw", "tx_samples"))
    start = int(sync["start_sample"]) - 1
    rx = raw[start:start + tx.size] * sync["polarity"]
    assert raw.size == 10000 and rx.size == tx.size == 3920
    np.testing.assert_allclose(rx / np.abs(raw).max(), d["rx_aligned"], atol=1e-12)
    bits = rx.reshape(-1, 10)
    np.testing.assert_array_equal(bits[:, :5].mean(1) > bits[:, 5:].mean(1), d["tx_bits"])
    x, y = tx - tx.mean(), rx - rx.mean()
    fit = x * ((x @ y) / (x @ x))
    snr = 10 * np.log10((fit @ fit) / np.sum((y - fit)**2))
    np.testing.assert_allclose(snr, 10*np.log10(sync["score"]**2/(1-sync["score"]**2)),
                               atol=1e-7)
    return bits, snr


def plot_eye(frames, phase, lo, hi):
    # Two successive bits, kept inside each capture. Count each adjacent
    # sample pair once, then interpolate for display only.
    traces = frames.reshape(-1, 20).astype(int)
    density = []
    for col in range(19):
        a, b = traces[:, col], traces[:, col+1]
        counts = np.bincount((a+128)*256+b+128, minlength=65536)
        pairs = np.flatnonzero(counts)
        for t in np.arange(8)/8:
            v = np.rint((1-t)*(pairs//256) + t*(pairs%256)).astype(int)
            density.append(np.bincount(v, weights=counts[pairs], minlength=256))
    fig, (eye, hist) = plt.subplots(1, 2, figsize=(7, 2.65), layout="constrained")
    eye.imshow(np.ma.masked_equal(np.array(density).T, 0), origin="lower",
               extent=(-0.00625, 1.89375, -128.5/COUNTS_PER_AU, 127.5/COUNTS_PER_AU), aspect="auto",
               cmap="viridis", norm=LogNorm(), interpolation="nearest")
    for x in ((5+phase)/10, 1+(5+phase)/10):
        eye.axvline(x, ls=":", lw=1, color="tab:red")
    limit = max(1.5, np.ceil(2*np.abs(frames).max()/COUNTS_PER_AU)/2)
    eye.set(xlabel="Time (bit periods)", ylabel="Amplitude (a.u.)",
            title="(a) Manchester eye", ylim=(-limit, limit))
    for v, color, name in ((lo, "#126782", "Low"), (hi, "#b54817", "High")):
        v = v / COUNTS_PER_AU
        hist.hist(v, bins=np.arange(-128.5, 128.5)/COUNTS_PER_AU, density=True, color=color,
                  histtype="step", label=name)
        x = np.linspace(v.min(), v.max(), 200)
        sd = v.std(ddof=1)
        hist.plot(x, np.exp(-0.5*((x-v.mean())/sd)**2)/(sd*np.sqrt(2*np.pi)),
                  "--", color=color, lw=1)
    hist.legend(frameon=False)
    hist.set(title="(b) Second-chip levels", xlabel="Amplitude (a.u.)",
             ylabel="Conditional density (1/a.u.)", xlim=(-limit, limit))
    fig.savefig(FIG / "campaign-eye.pdf", dpi=300)
    plt.close(fig)


def save_csv(name, rows):
    with (OUT / name).open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)


def main():
    OUT.mkdir(exist_ok=True)
    summaries, captures = [], []
    for session in SESSIONS:
        paths = sorted((RUNS / session).glob("message_*_p01.mat"))
        assert [p.name for p in paths] == [f"message_{i:010}_p01.mat" for i in range(1, 858)]
        records = [read_capture(p) for p in paths]
        frames = np.stack([r[0] for r in records])
        chips = frames.reshape(-1, 5)
        qs = np.array([levels(column)[1] for column in chips.T])
        phase = np.argmax(np.roll(qs, 1) + qs + np.roll(qs, -1))
        opening, q, lo, hi = levels(frames[:, :, 5+phase].ravel())
        summaries.append(dict(session=session, packets=len(paths), phase_zero_based=phase,
                              n_low=lo.size, n_high=hi.size, mean_low=lo.mean(),
                              mean_high=hi.mean(), sd_low=lo.std(ddof=1), sd_high=hi.std(ddof=1),
                              eye_counts=opening, eye_au=opening/COUNTS_PER_AU,
                              q_linear=q, q_db=20*np.log10(q),
                              ber_q=0.5*math.erfc(q/math.sqrt(2)),
                              median_snr_db=np.median([r[1] for r in records])))
        captures.extend(dict(session=session, packet=i, snr_db=snr)
                        for i, (_, snr) in enumerate(records, 1))
        if session == SESSIONS[0]:
            plot_eye(frames, phase, lo, hi)
        print(summaries[-1])
    save_csv("summary.csv", summaries)
    save_csv("packet_snr.csv", captures)


if __name__ == "__main__":
    main()
