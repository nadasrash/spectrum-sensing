clc; clear; close all;
rng(42);  % reproducibility

cfg = bluetoothWaveformConfig;
cfg.PacketType = '2-DH1';
cfg.Mode       = 'EDR2M';

fs_native = 8e6;
fs        = 20e6;

waveforms = [];
for i = 1:286
    r = randi([0,1], 144, 1);
    waveform = bluetoothWaveformGenerator(r, cfg);
    stop = find(abs(waveform) > 0, 1, 'last');
    signal_only = waveform(1:stop);
    waveforms = [waveforms; signal_only];
end

% Resample 8 MHz -> 20 MHz
waveforms = resample(waveforms, 5, 2);
waveforms = waveforms / sqrt(mean(abs(waveforms).^2));

available_windows = floor(length(waveforms) / 1024);
fprintf('Available windows after resampling: %d\n', available_windows);

channel = wlanTGnChannel( ...
    'SampleRate',         fs,        ...
    'DelayProfile',       'Model-C', ...
    'CarrierFrequency',   2.441e9,   ...
    'EnvironmentalSpeed', 1.2);

num_snr     = length(-20:2:10);
num_windows = 1000;
total       = num_snr * num_windows * 2;

if available_windows < num_windows
    error('Not enough windows! Have %d, need %d.', available_windows, num_windows);
end

windows_real = zeros(total, 1024, 'single');
windows_imag = zeros(total, 1024, 'single');
labels       = zeros(total, 1);
snr_labels   = zeros(total, 1);
chunk_ids    = zeros(total, 1, 'int32');

idx = 1;
uncertainty_dB = 2;

% H1: signal + noise
for snr = -20:2:10
    signal_power = 10^(snr/10);
    for j = 1:num_windows
        chunk = waveforms((j-1)*1024 + 1 : j*1024);

        A_sat = 1.0 + 0.5 * rand();
        p     = 1.0 + 1.0 * rand();
        chunk = rapp_paa(chunk, A_sat, p);
        chunk(~isfinite(chunk)) = 0;
        chunk = chunk / sqrt(mean(abs(chunk).^2));

        reset(channel);
        chunk = channel(chunk);
        chunk = chunk / sqrt(mean(abs(chunk).^2));

        scaled_chunk = chunk * sqrt(signal_power);

        noise_var    = 10^((uncertainty_dB * (2*rand()-1))/10);
        noise        = sqrt(noise_var/2) * (randn(1024,1) + 1j*randn(1024,1));
        noisy_signal = scaled_chunk + noise;

        I_in  = real(noisy_signal);
        Q_in  = imag(noisy_signal);
        alpha = 0.10 * randn();
        phi   = deg2rad(5 * randn());
        I_out = (1 + alpha) .* I_in .* cos(phi/2) - Q_in .* sin(phi/2);
        Q_out = (1 + alpha) .* I_in .* sin(phi/2) + Q_in .* cos(phi/2);
        noisy_signal = I_out + 1j * Q_out;

        cfo_hz       = 30000 * randn();
        n            = (0:length(noisy_signal)-1)';
        noisy_signal = noisy_signal .* exp(1j * 2 * pi * cfo_hz * n / fs);

        dc           = 0.02 * (randn() + 1j * randn());
        noisy_signal = noisy_signal + dc;

        windows_real(idx, :) = single(real(noisy_signal))';
        windows_imag(idx, :) = single(imag(noisy_signal))';
        labels(idx)          = 1;
        snr_labels(idx)      = snr;
        chunk_ids(idx)       = int32(j);
        idx = idx + 1;
    end
end

% H0: noise only
for snr = -20:2:10
    for j = 1:num_windows
        noise_var    = 10^((uncertainty_dB * (2*rand()-1))/10);
        noise_window = sqrt(noise_var/2) * (randn(1024,1) + 1j*randn(1024,1));

        dc           = 0.02 * (randn() + 1j * randn());
        noise_window = noise_window + dc;

        windows_real(idx, :) = single(real(noise_window))';
        windows_imag(idx, :) = single(imag(noise_window))';
        labels(idx)          = 0;
        snr_labels(idx)      = snr;
        chunk_ids(idx)       = int32(-1);
        idx = idx + 1;
    end
end

save('bluetooth_full_dataset_v3_chunkaware.mat', ...
    'windows_real', 'windows_imag', 'labels', 'snr_labels', 'chunk_ids');
fprintf('Done! Bluetooth FULL dataset v3 (chunkaware): %d x %d\n', size(windows_real));
fprintf('Total H1: %d | Total H0: %d\n', sum(labels==1), sum(labels==0));
