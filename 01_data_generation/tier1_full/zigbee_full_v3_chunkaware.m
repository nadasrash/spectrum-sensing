clc; clear; close all;
rng(42);  % reproducibility

zigbeeCfg = lrwpanOQPSKConfig(Band=2450, PSDULength=127, SamplesPerChip=8);
numBits   = 127 * 8;
fs_native = 16e6;
fs        = 20e6;

waveforms_zigbee = [];
for i = 1:150
    bits = randi([0,1], numBits, 1);
    waveform = lrwpanWaveformGenerator(bits, zigbeeCfg);
    stop = find(abs(waveform) > 0, 1, 'last');
    signal_only = waveform(1:stop);
    waveforms_zigbee = [waveforms_zigbee; signal_only];
end

waveforms_zigbee = resample(waveforms_zigbee, 20, 16);
waveforms_zigbee = waveforms_zigbee / sqrt(mean(abs(waveforms_zigbee).^2));

available_windows = floor(length(waveforms_zigbee) / 1024);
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

windows_zigbee_real = zeros(total, 1024, 'single');
windows_zigbee_imag = zeros(total, 1024, 'single');
labels_zigbee       = zeros(total, 1);
snr_labels_zigbee   = zeros(total, 1);
chunk_ids_zigbee    = zeros(total, 1, 'int32');

idx = 1;
uncertainty_dB = 2;

% H1: signal + noise
for snr = -20:2:10
    signal_power = 10^(snr/10);
    for j = 1:num_windows
        chunk = waveforms_zigbee((j-1)*1024 + 1 : j*1024);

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

        windows_zigbee_real(idx, :) = single(real(noisy_signal))';
        windows_zigbee_imag(idx, :) = single(imag(noisy_signal))';
        labels_zigbee(idx)          = 1;
        snr_labels_zigbee(idx)      = snr;
        chunk_ids_zigbee(idx)       = int32(j);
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

        windows_zigbee_real(idx, :) = single(real(noise_window))';
        windows_zigbee_imag(idx, :) = single(imag(noise_window))';
        labels_zigbee(idx)          = 0;
        snr_labels_zigbee(idx)      = snr;
        chunk_ids_zigbee(idx)       = int32(-1);
        idx = idx + 1;
    end
end

save('zigbee_full_dataset_v3_chunkaware.mat', ...
    'windows_zigbee_real', 'windows_zigbee_imag', 'labels_zigbee', 'snr_labels_zigbee', 'chunk_ids_zigbee');
fprintf('Done! Zigbee FULL dataset v3 (chunkaware): %d x %d\n', size(windows_zigbee_real));
fprintf('Total H1: %d | Total H0: %d\n', sum(labels_zigbee==1), sum(labels_zigbee==0));
