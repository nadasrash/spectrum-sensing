# Spectrum Sensing at 2.4 GHz — ML vs Energy Detection

Machine-learning spectrum sensing / occupancy detection in the 2.4 GHz ISM band.
The task is binary: classify each 1024-sample complex IQ window as **Empty (H0)**
or **Target present (H1)**. Signals are sampled at `fs = 20 MHz`, centered at
`fc = 2.441 GHz`. Trained protocols are Bluetooth (EDR2M, 2-DH1), Wi-Fi
(802.11n HT, MCS 0), and Zigbee (O-QPSK, 2450 MHz); LTE is held out as an
out-of-distribution test.

The repository covers the full pipeline: synthetic data generation, model
training and evaluation, over-the-air capture on USRP hardware, sim-to-real
validation, and a live demo.

## Repository layout

Sections are numbered in pipeline order (generate → train → capture → validate →
demo). The numbers are only for ordering; rename freely.

```
01_data_generation/      Synthetic IQ datasets (MATLAB)
02_ml_models/            EDA + training/evaluation notebooks (Colab)
03_ota_capture/          USRP transmit + receive sweep scripts (TX / RX)
04_real_data_validation/ Sim-to-real validation on OTA captures
05_live_demo/            Live USRP inference dashboard (ML vs ED)
```

### 01_data_generation
MATLAB scripts that synthesize the training data as a three-tier ablation, so the
effect of each impairment stage can be isolated. Every tier uses the identical
loop structure, packet counts, SNR sweep (`-20:2:10` dB), and window count.

- `tier1_full/` — Rapp PA nonlinearity + IEEE 802.11 TGn Model-C fading + AWGN
  (with noise uncertainty) + RX impairments (IQ imbalance, CFO, DC offset).
- `tier2_channel_only/` — TGn-C fading + AWGN, no TX/RX impairments.
- `tier3_awgn_only/` — AWGN only.
- `rapp_paa.m` — Rapp solid-state PA model (used by tier 1).

Each tier has per-protocol generators (`bluetooth_*`, `wifi_*`, `zigbee_*`) plus a
`combine_*` script that merges the three protocols, assigns a `waveform_id`, and
writes a global `chunk_id` for a **chunk-aware train/test split** (the same
underlying signal segment never lands in both train and test).

Run order per tier (from that tier's folder, with the data-generation folder on the
MATLAB path so `rapp_paa` resolves):

```matlab
addpath(genpath('01_data_generation'));
bluetooth_full_v3_chunkaware    % -> bluetooth_full_dataset_v3_chunkaware.mat
wifi_full_v3_chunkaware
zigbee_full_v3_chunkaware
combine_full_v3_chunkaware      % -> combined_full_dataset_v3_chunkaware.mat
```

### 02_ml_models
Colab notebooks (T4) for analysis, training, and evaluation.

- `eda_features.ipynb` — exploratory analysis: per-class PSD at high/low SNR, IQ
  scatter, magnitude histograms, and 11 candidate scalar features with H0/H1
  separability and a correlation matrix.
- `train_tier1_full.ipynb`, `train_tier2_channel.ipynb`, `train_tier3_awgn.ipynb` —
  one notebook per data tier. Each trains the classical models (LR, XGB, RF) on 4
  hand-crafted features and nine deep models (CNN / TCN / CNN-LSTM × raw IQ / PSD /
  features), with an Energy Detector baseline. Reports Pd@Pfa=0.01, AUC, ROC, plus
  a multi-seed run for confidence intervals. The active tier is selected by the
  `DATASET_TAG` variable near the top.

These notebooks read `combined_<tier>_dataset_v3_chunkaware.mat` and write per-model
scores, normalization stats (`norm_stats_*.npz` / `scaler_feat_*.pkl`), figures, and
model weights (e.g. `CNN_psd.pt`) to a Drive directory.

### 03_ota_capture (TX / RX)
Two-laptop USRP capture pipeline, run on separate radios.

- `bluetooth_transmitter.m` — gap-free TX gain sweep. Transmits a chosen content
  (`target` protocol / synthetic `interferer` / `mixed`) across a gain list with a
  leading TX_OFF (noise-floor) phase.
- `bluetooth_rx_sweep_capture.m` — synchronized continuous RX. Tags each phase with
  a 3-class scenario label (0 Empty / 1 Non-target / 2 Target), runs sweep-quality
  checks, and writes IQ + metadata to `.xlsx` per phase.
- `sample_captures/capture_BT_OFF.mat` — one example capture.

`CONTENT`, `PROTOCOL`, and the gain list must match between the TX and RX scripts
for a given run.

### 04_real_data_validation
- `ota_results_cnn_vs_ed.ipynb` — sim-to-real validation. Reuses the trained
  `CNN_psd` weights and saved normalization stats, then computes held-out ROC,
  per-protocol × SNR AUC, and Pd@Pfa=0.01 on the OTA captures (CNN_psd vs ED).

### 05_live_demo
Live occupancy detection on a USRP B200, comparing the ML classifier against the
Energy Detector in real time.

- `spectrum_analyzer_live.m` — entry point. Connects to the USRP, estimates the
  noise floor, and runs the live loop.
- `SpectrumAnalyzerGUI.m` — dashboard (PSD + ML and ED confidence panels).
- `infer.py` — Python inference bridge called from MATLAB via `pyenv`. Loads the
  PSD-CNN checkpoint and applies the gating / temperature / persistence / latch
  logic to produce P(signal present).
- `CNN_psd.pt` — trained PSD-CNN weights.

Run:
```matlab
cd 05_live_demo
spectrum_analyzer_live
```

## Requirements

**MATLAB** (data generation, OTA capture, live demo):
Communications Toolbox, WLAN Toolbox, Bluetooth Toolbox, LTE Toolbox, Signal
Processing Toolbox, and the Communications Toolbox Support Package for USRP Radio
(capture + live demo only). The live demo additionally needs a MATLAB-linked Python
(`pyenv`) with `torch` and `numpy` importable.

**Python** (notebooks): `torch`, `numpy`, `scipy`, `scikit-learn`, `xgboost`,
`pandas`, `matplotlib`. The training notebooks are written for Google Colab (T4).

## Artifacts not committed

These are produced by the pipeline or live capture and are intentionally excluded
(see `.gitignore`):

- `combined_*_dataset_v3_chunkaware.mat` and per-protocol `*.mat` — output of
  section 01 (large).
- `norm_stats.mat` (`mu_psd`, `sig_psd`) — required by the live demo; saved during
  training.
- OTA `.xlsx` captures and the consolidated `real_dataset.npz` — required by
  section 04.

## Hardware

Captures and the live demo were run on USRP B200-class radios at `fc = 2.441 GHz`,
`fs = 20 MHz`. TX and RX use pinned serial numbers in the scripts — update these to
your own devices.
