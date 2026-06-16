clc; clear; close all;
rng(42);  % reproducibility

wifiCfg            = wlanHTConfig;
wifiCfg.MCS        = 0;
wifiCfg.PSDULength = 1024;
numBits            = wifiCfg.PSDULength * 8;
fs                 = 20e6;

waveforms_wifi = [];
for i = 1:50
    bits = randi([0,1], numBits, 1);
    waveform = wlanWaveformGenerator(bits, wifiCfg);
    stop = find(abs(waveform) > 0, 1, 'last');
    signal_only = waveform(1:stop);
    waveforms_wifi = [waveforms_wifi; signal_only];
end

waveforms_wifi = waveforms_wifi / sqrt(mean(abs(waveforms_wifi).^2));

available_windows = floor(length(waveforms_wifi) / 1024);
fprintf('Available windows: %d\n', available_windows);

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

windows_wifi_real = zeros(total, 1024, 'single');
windows_wifi_imag = zeros(total, 1024, 'single');
labels_wifi       = zeros(total, 1);
snr_labels_wifi   = zeros(total, 1);
chunk_ids_wifi    = zeros(total, 1, 'int32');

idx = 1;
uncertainty_dB = 2;

% H1: signal + noise
for snr = -20:2:10
    signal_power = 10^(snr/10);
    for j = 1:num_windows
        chunk = waveforms_wifi((j-1)*1024 + 1 : j*1024);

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

        windows_wifi_real(idx, :) = single(real(noisy_signal))';
        windows_wifi_imag(idx, :) = single(imag(noisy_signal))';
        labels_wifi(idx)          = 1;
        snr_labels_wifi(idx)      = snr;
        chunk_ids_wifi(idx)       = int32(j);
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

        windows_wifi_real(idx, :) = single(real(noise_window))';
        windows_wifi_imag(idx, :) = single(imag(noise_window))';
        labels_wifi(idx)          = 0;
        snr_labels_wifi(idx)      = snr;
        chunk_ids_wifi(idx)       = int32(-1);
        idx = idx + 1;
    end
end

save('wifi_full_dataset_v3_chunkaware.mat', ...
    'windows_wifi_real', 'windows_wifi_imag', 'labels_wifi', 'snr_labels_wifi', 'chunk_ids_wifi');
fprintf('Done! WiFi FULL dataset v3 (chunkaware): %d x %d\n', size(windows_wifi_real));
fprintf('Total H1: %d | Total H0: %d\n', sum(labels_wifi==1), sum(labels_wifi==0));
