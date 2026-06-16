clc; clear; close all;
rng(42);

load('bluetooth_channel_only_dataset_v3_chunkaware.mat');
load('wifi_channel_only_dataset_v3_chunkaware.mat');
load('zigbee_channel_only_dataset_v3_chunkaware.mat');

n_bt = size(windows_real, 1);
n_wi = size(windows_wifi_real, 1);
n_zb = size(windows_zigbee_real, 1);
fprintf('Bluetooth: %d windows | WiFi: %d windows | Zigbee: %d windows\n', n_bt, n_wi, n_zb);

% offset chunk ids per protocol so they don't collide (H0 stays -1)
chunk_ids_bt_global     = chunk_ids;
chunk_ids_wifi_global   = chunk_ids_wifi;
chunk_ids_zigbee_global = chunk_ids_zigbee;

mask_wi_h1 = chunk_ids_wifi_global   > 0;
mask_zb_h1 = chunk_ids_zigbee_global > 0;
chunk_ids_wifi_global(mask_wi_h1)   = chunk_ids_wifi_global(mask_wi_h1)   + 10000;
chunk_ids_zigbee_global(mask_zb_h1) = chunk_ids_zigbee_global(mask_zb_h1) + 20000;

all_windows_real = [windows_real;    windows_wifi_real;    windows_zigbee_real];
all_windows_imag = [windows_imag;    windows_wifi_imag;    windows_zigbee_imag];
all_labels       = [labels;          labels_wifi;          labels_zigbee];
all_snr          = [snr_labels;      snr_labels_wifi;      snr_labels_zigbee];
all_waveform_id  = [zeros(n_bt,1);   ones(n_wi,1);         2*ones(n_zb,1)];
all_chunk_ids    = [chunk_ids_bt_global;     chunk_ids_wifi_global;   chunk_ids_zigbee_global];

shuffle_idx      = randperm(length(all_labels));
all_windows_real = all_windows_real(shuffle_idx, :);
all_windows_imag = all_windows_imag(shuffle_idx, :);
all_labels       = all_labels(shuffle_idx);
all_snr          = all_snr(shuffle_idx);
all_waveform_id  = all_waveform_id(shuffle_idx);
all_chunk_ids    = all_chunk_ids(shuffle_idx);

save('combined_channel_only_dataset_v3_chunkaware.mat', ...
    'all_windows_real', 'all_windows_imag', ...
    'all_labels', 'all_snr', 'all_waveform_id', 'all_chunk_ids');

fprintf('\n=== Combined CHANNEL-ONLY Dataset v3 ===\n');
fprintf('Total windows: %d x %d\n', size(all_windows_real));
fprintf('Total H0: %d | Total H1: %d\n', sum(all_labels==0), sum(all_labels==1));
fprintf('Bluetooth: %d | WiFi: %d | Zigbee: %d\n', ...
    sum(all_waveform_id==0), sum(all_waveform_id==1), sum(all_waveform_id==2));
fprintf('Unique global chunk IDs (H1 only): %d\n', ...
    length(unique(all_chunk_ids(all_chunk_ids > 0))));
fprintf('Saved to: combined_channel_only_dataset_v3_chunkaware.mat\n');
