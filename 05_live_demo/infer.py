# -*- coding: utf-8 -*-
"""infer.py - Python inference bridge for MATLAB's pyenv interface.

MATLAB calls:
    py.infer.load_model(pt_path)              -> 'ok'   (once at startup)
    py.infer.set_noise_baseline(psd_block)    -> float  (during TX_OFF; optional)
    py.infer.infer(psd_norm)                  -> float  (live, per window - gated)
    py.infer.infer_batch(psd_matrix, gate)    -> array  (offline sweep eval)
    py.infer.reset_history()                  -> 'ok'   (clear state)

Architecture matches the binary CNN_psd checkpoint. Output is P(signal present).

CONFIDENCE BOOSTING / ROBUSTNESS:

  1. TEMPERATURE_SCALE divides the model's logit before sigmoid (T<1 sharpens).
  2. GATE-AGREEMENT BOOST. When the structure gate fires strongly AND the
     model agrees, output is lifted via max(model_prob, gate_confidence).
  3. INTERNAL_EMA averages probabilities over recent non-gated frames.
  4. GATED-FRAME PERSISTENCE. Bursty signals (WiFi packets, BT hops) have
     gaps. Hold previous detection (decayed) across short gaps instead of
     dropping to 0.
  5. ACTIVATION LATCH. Brief ambient signals (lab WiFi, BT devices, USB-3
     leakage) can momentarily trigger the gate. Require N consecutive
     present frames before declaring detection.
"""

import numpy as np
import torch
import torch.nn as nn
from collections import deque


# CONFIDENCE BOOSTING
TEMPERATURE_SCALE     = 0.5     # <1 sharpens model output. 1.0 = disabled.
INTERNAL_EMA_WINDOW   = 4       # smooth over last N non-gated probs.

# Gate-agreement boost
GATE_BOOST_ENABLED    = True
MODEL_AGREE_THRESHOLD = 0.50
GATE_STRENGTH_K       = 1.5
GATE_STRENGTH_CENTER  = 1.5

# Gated-frame persistence (bridges packet gaps in bursty signals)
PERSISTENCE_ENABLED        = True
PERSISTENCE_MAX_FRAMES     = 5
PERSISTENCE_DECAY          = 0.85
PERSISTENCE_MIN_FOR_BRIDGE = 0.7

# Activation latch (suppress brief ambient false positives)
LATCH_ENABLED        = True
LATCH_FRAMES_TO_ARM  = 3


# STRUCTURE GATE
MEAN_THRESHOLD          = 19.767
DYNAMIC_RANGE_THRESHOLD = 0.003
MEAN_MARGIN             = 2.0
VERBOSE                 = True


class CNN_psd(nn.Module):
    """Architecture matching scores_full/CNN_psd.pt exactly."""
    def __init__(self, n_classes=1):
        super().__init__()
        self.features = nn.Sequential(
            nn.Conv1d(1, 16, kernel_size=8, padding=4),
            nn.BatchNorm1d(16), nn.ReLU(), nn.MaxPool1d(2),
            nn.Conv1d(16, 32, kernel_size=8, padding=4),
            nn.BatchNorm1d(32), nn.ReLU(), nn.MaxPool1d(2),
            nn.Conv1d(32, 64, kernel_size=8, padding=4),
            nn.BatchNorm1d(64), nn.ReLU(), nn.MaxPool1d(2),
        )
        self.classifier = nn.Sequential(
            nn.Flatten(),
            nn.Linear(64 * 8, 64), nn.ReLU(), nn.Dropout(0.5),
            nn.Linear(64, n_classes),
        )

    def forward(self, x):
        if x.ndim == 2:
            x = x.unsqueeze(1)
        return self.classifier(self.features(x))


_MODEL = None
_NOISE_MEAN = None
_PROB_HISTORY = deque(maxlen=INTERNAL_EMA_WINDOW)
_LAST_DETECTED_PROB = 0.0
_CONSECUTIVE_GATED = 0
_CONSECUTIVE_PRESENT = 0


def load_model(pt_path):
    global _MODEL
    sd = torch.load(pt_path, map_location='cpu')
    if isinstance(sd, dict) and 'state_dict' in sd:
        sd = sd['state_dict']
    m = CNN_psd(n_classes=1)
    m.load_state_dict(sd, strict=True)
    m.eval()
    _MODEL = m
    _PROB_HISTORY.clear()
    print('[infer] model loaded. T={}  EMA={}  GateBoost={}  '
          'Persistence={}({})  Latch={}({})'.format(
              TEMPERATURE_SCALE, INTERNAL_EMA_WINDOW, GATE_BOOST_ENABLED,
              PERSISTENCE_ENABLED, PERSISTENCE_MAX_FRAMES,
              LATCH_ENABLED, LATCH_FRAMES_TO_ARM),
          flush=True)
    return 'ok'


def set_noise_baseline(psd_block):
    global _NOISE_MEAN
    block = np.asarray(psd_block, dtype=np.float32)
    _NOISE_MEAN = float(block.mean())
    print('[gate] noise baseline mean = {:.4f}'.format(_NOISE_MEAN), flush=True)
    return _NOISE_MEAN


def reset_noise_baseline():
    global _NOISE_MEAN
    _NOISE_MEAN = None
    return 'ok'


def reset_history():
    """Clear all stateful detection variables."""
    global _LAST_DETECTED_PROB, _CONSECUTIVE_GATED, _CONSECUTIVE_PRESENT
    _PROB_HISTORY.clear()
    _LAST_DETECTED_PROB = 0.0
    _CONSECUTIVE_GATED = 0
    _CONSECUTIVE_PRESENT = 0
    return 'ok'


def _prep(psd_norm):
    return np.asarray(psd_norm, dtype=np.float32).reshape(-1)


def _gate_metrics(arr):
    """Return (present, mean_val, dynamic_range, gate_strength)."""
    mean_val = float(arr.mean())
    dynamic_range = float(arr.max() - np.median(arr))

    if _NOISE_MEAN is not None:
        bb_excess = mean_val - _NOISE_MEAN
        bb_strength = bb_excess / max(MEAN_MARGIN, 1e-6)
    else:
        bb_excess = mean_val - MEAN_THRESHOLD
        bb_strength = bb_excess / max(MEAN_MARGIN, 1e-6)

    nb_strength = dynamic_range / max(DYNAMIC_RANGE_THRESHOLD, 1e-6)
    gate_strength = max(bb_strength, nb_strength)
    present = (bb_strength > 1.0) or (nb_strength > 1.0)
    return present, mean_val, dynamic_range, gate_strength


def _gate_confidence(gate_strength):
    """Map gate strength to confidence via logistic curve."""
    x = (gate_strength - GATE_STRENGTH_CENTER) * GATE_STRENGTH_K
    return float(1.0 / (1.0 + np.exp(-x)))


def _model_prob(arr, apply_temperature=True):
    x = torch.from_numpy(arr).reshape(1, 1, -1)
    with torch.no_grad():
        logit = _MODEL(x).item()
    if apply_temperature and TEMPERATURE_SCALE != 1.0:
        logit = logit / TEMPERATURE_SCALE
    return float(1.0 / (1.0 + np.exp(-logit)))


def _smooth_prob(new_prob):
    """Recency-weighted average over the EMA buffer."""
    _PROB_HISTORY.append(new_prob)
    if len(_PROB_HISTORY) == 1:
        return new_prob
    n = len(_PROB_HISTORY)
    weights = np.arange(1, n + 1, dtype=np.float32)
    weights /= weights.sum()
    return float(np.average(list(_PROB_HISTORY), weights=weights))


def infer(psd_norm):
    """Live path: latch + gate + model + persistence -> P(present)."""
    global _LAST_DETECTED_PROB, _CONSECUTIVE_GATED, _CONSECUTIVE_PRESENT

    if _MODEL is None:
        raise RuntimeError('Model not loaded. Call load_model(path) first.')

    arr = _prep(psd_norm)
    present, mean_val, dr, gate_strength = _gate_metrics(arr)

    # GATED frame path
    if not present:
        _CONSECUTIVE_GATED += 1
        _CONSECUTIVE_PRESENT = 0

        # Persistence bridge: hold previous strong detection across brief gaps
        if (PERSISTENCE_ENABLED
                and _CONSECUTIVE_GATED <= PERSISTENCE_MAX_FRAMES
                and _LAST_DETECTED_PROB >= PERSISTENCE_MIN_FOR_BRIDGE):
            bridged = _LAST_DETECTED_PROB * (PERSISTENCE_DECAY ** _CONSECUTIVE_GATED)
            if VERBOSE:
                print('mean={:.4f}  dr={:.4f}  gs={:.2f}  '
                      'BRIDGE({}/{}) -> {:.3f}'.format(
                          mean_val, dr, gate_strength,
                          _CONSECUTIVE_GATED, PERSISTENCE_MAX_FRAMES, bridged),
                      flush=True)
            return bridged

        # No bridge: real gap
        _PROB_HISTORY.clear()
        _LAST_DETECTED_PROB = 0.0
        if VERBOSE:
            print('mean={:.4f}  dr={:.4f}  gs={:.2f}  GATED  -> 0.000'.format(
                mean_val, dr, gate_strength), flush=True)
        return 0.0

    # Signal present: latch logic
    _CONSECUTIVE_GATED = 0
    _CONSECUTIVE_PRESENT += 1

    # Activation latch
    if LATCH_ENABLED and _CONSECUTIVE_PRESENT < LATCH_FRAMES_TO_ARM:
        if VERBOSE:
            print('mean={:.4f}  dr={:.4f}  gs={:.2f}  '
                  'ARMING({}/{}) -> 0.000'.format(
                      mean_val, dr, gate_strength,
                      _CONSECUTIVE_PRESENT, LATCH_FRAMES_TO_ARM),
                  flush=True)
        return 0.0

    # Latch armed: compute full detection probability
    raw = _model_prob(arr, apply_temperature=True)

    if GATE_BOOST_ENABLED and raw >= MODEL_AGREE_THRESHOLD:
        gate_conf = _gate_confidence(gate_strength)
        combined = max(raw, gate_conf)
    else:
        gate_conf = float('nan')
        combined = raw

    smoothed = _smooth_prob(combined)
    _LAST_DETECTED_PROB = smoothed

    if VERBOSE:
        gc_str = '{:.3f}'.format(gate_conf) if not np.isnan(gate_conf) else '0.000'
        print('mean={:.4f}  dr={:.4f}  gs={:.2f}  '
              'raw={:.3f}  gconf={}  comb={:.3f}  smooth={:.3f}'.format(
                  mean_val, dr, gate_strength, raw, gc_str, combined, smoothed),
              flush=True)

    return smoothed


def infer_raw(psd_norm):
    """Ungated, no-temperature model probability. Use for ROC analysis."""
    if _MODEL is None:
        raise RuntimeError('Model not loaded. Call load_model(path) first.')
    return _model_prob(_prep(psd_norm), apply_temperature=False)


def infer_batch(psd_matrix, use_gate=False):
    """Vectorized inference over an N x L stack of normalized PSDs."""
    if _MODEL is None:
        raise RuntimeError('Model not loaded. Call load_model(path) first.')
    M = np.asarray(psd_matrix, dtype=np.float32)
    if M.ndim == 1:
        M = M.reshape(1, -1)
    x = torch.from_numpy(M).unsqueeze(1)
    with torch.no_grad():
        logits = _MODEL(x).reshape(-1).cpu().numpy()
    if use_gate and TEMPERATURE_SCALE != 1.0:
        logits = logits / TEMPERATURE_SCALE
    probs = (1.0 / (1.0 + np.exp(-logits))).astype(np.float32)
    if not use_gate:
        return probs

    out = probs.copy()
    for i in range(M.shape[0]):
        present, _, _, gs = _gate_metrics(M[i])
        if not present:
            out[i] = 0.0
        elif GATE_BOOST_ENABLED and probs[i] >= MODEL_AGREE_THRESHOLD:
            out[i] = max(probs[i], _gate_confidence(gs))
    return out


if __name__ == '__main__':
    import sys
    pt = sys.argv[1] if len(sys.argv) > 1 else 'CNN_psd.pt'
    print('Loading: {}'.format(pt))
    print('Status:', load_model(pt))
    noise = np.random.randn(8, 64).astype(np.float32)
    set_noise_baseline(noise)
    psd = np.random.randn(64)
    print('infer (full pipeline) : {:.4f}'.format(infer(psd)))
    print('infer_raw             : {:.4f}'.format(infer_raw(psd)))
    batch = np.random.randn(5, 64)
    print('infer_batch raw       :', infer_batch(batch, use_gate=False))
    print('infer_batch gated     :', infer_batch(batch, use_gate=True))