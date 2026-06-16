function bluetooth_rx_sweep_capture()
%  RX SWEEP CAPTURE — 3-CLASS INTERFERENCE-AWARE VERSION.
%  Continuous capture aligned with bluetooth_transmitter.m.
%
%  Supports protocols: bluetooth | wifi | zigbee | lte
%
%  WHAT CHANGED vs the binary version:
%    Each captured phase is now tagged with a 3-class scenario label
%    instead of a binary detected_H1:
%
%      TX_OFF phase                       -> scenario_class = 0  (Empty)
%      TX_ON & CONTENT = 'interferer'     -> scenario_class = 1  (Non-target)
%      TX_ON & CONTENT = 'target'|'mixed' -> scenario_class = 2  (Target)
%
%    detected_H1 is still written (= 1 iff scenario_class == 2) so the
%    old binary loader path keeps working.
%
%  CONTENT and PROTOCOL MUST MATCH bluetooth_transmitter.m for this run.
%
%  Zewail City — CIE 599 Team 13. Run on the RX laptop only.

% USER PARAMETERS
% >>> THESE MUST MATCH bluetooth_transmitter.m EXACTLY <
    CONTENT               = 'target';        % 'target' | 'interferer' | 'mixed'
    PROTOCOL              = 'lte';           % 'bluetooth' | 'wifi' | 'zigbee' | 'lte'
    TX_GAIN_LIST          = [40, 50];        % two gains for OOD test (mid + high SNR)
    DURATION_PER_GAIN_S   = 30;
    TX_OFF_DURATION_S     = 30;
    INTERSTAGE_SILENCE_S  = 2;
% RX-side hardware settings (NOT swept — fixed for noise-floor calibration)
    RX_FC_HZ          = 2.441e9;
    RX_FS_HZ          = 20e6;
    RX_GAIN_DB        = 40;
    RX_SERIAL         = '31150DA';   % pin the RX USRP. Must be the OTHER
%                                      radio (TX uses 311634D). '' = auto.
    FRAME_LEN         = 4096;
    WINDOWS_PER_PHASE = 1000;
    COUNTDOWN_S       = 5;
    OUT_DIR           = 'C:\Users\ahmed\Documents\MATLAB\New folder';

    CONTENT  = lower(CONTENT);
    PROTOCOL = lower(PROTOCOL);
    if ~ismember(CONTENT, {'target','interferer','mixed'})
        error('CONTENT must be target | interferer | mixed. Got: %s', CONTENT);
    end
    if ~strcmp(CONTENT,'interferer') && ...
       ~ismember(PROTOCOL, {'bluetooth','wifi','zigbee','lte'})
        error('PROTOCOL must be bluetooth | wifi | zigbee | lte. Got: %s', PROTOCOL);
    end

% Same tag scheme as the transmitter
%   BT_TGT / WIFI_TGT / ZIGBEE_TGT / LTE_TGT -> Class 2
%   INTF                                      -> Class 1
%   BT_MIX / WIFI_MIX / ZIGBEE_MIX / LTE_MIX  -> Class 2 (S4)
    proto_short = upper(strrep(PROTOCOL,'bluetooth','BT'));
    switch CONTENT
        case 'target',     CONTENT_TAG = sprintf('%s_TGT', proto_short);
        case 'interferer', CONTENT_TAG = 'INTF';
        case 'mixed',      CONTENT_TAG = sprintf('%s_MIX', proto_short);
    end

% scenario_class for the TX_ON phases of this run
    if strcmp(CONTENT,'interferer')
        ON_CLASS = 1;     % non-target interference
    else
        ON_CLASS = 2;     % target present (clean or mixed)
    end

    K_RING   = ceil(WINDOWS_PER_PHASE * 1024 / FRAME_LEN);
    n_stages = length(TX_GAIN_LIST);
    total_s  = TX_OFF_DURATION_S + n_stages * DURATION_PER_GAIN_S + ...
               n_stages * INTERSTAGE_SILENCE_S;
    fprintf('==================================================\n');
    fprintf(' RX Sweep Capture (3-class)\n');
    fprintf(' Content / tag       : %s  (%s)\n', upper(CONTENT), CONTENT_TAG);
    fprintf(' TX_ON scenario_class: %d\n', ON_CLASS);
    fprintf(' Centre freq         : %.3f GHz\n', RX_FC_HZ/1e9);
    fprintf(' Sample rate         : %.0f Msps\n', RX_FS_HZ/1e6);
    fprintf(' RX gain (fixed)     : %d dB\n', RX_GAIN_DB);
    fprintf(' TX gain values (dB) : %s\n', mat2str(TX_GAIN_LIST));
    fprintf(' Windows per phase   : %d (1024 samples each)\n', WINDOWS_PER_PHASE);
    fprintf(' Total capture time  : %.0f s (= %.1f min)\n', total_s, total_s/60);
    fprintf('==================================================\n');

    %% USRP detect
    fprintf('[1/4] Scanning for USRP...\n');
    [platform, serial] = detect_usrp(RX_SERIAL);
    if isempty(platform), fprintf('   No USRP found. Aborting.\n'); return; end

    %% Connect
    fprintf('[2/4] Connecting to %s [%s]...\n', serial, platform);
    rx = create_receiver(platform, serial, RX_FC_HZ, RX_FS_HZ, RX_GAIN_DB, FRAME_LEN);
    if isempty(rx), return; end
    for i = 1:10, try, step(rx); catch, end, end

    %% Synchronisation
    fprintf('\n[3/4] Press ENTER to start the synchronisation countdown.\n');
    fprintf('      At GO, press ENTER on the TX laptop within ~%d s.\n', COUNTDOWN_S);
    pause;
    for s = COUNTDOWN_S:-1:1
        fprintf('   %d...\n', s); pause(1);
    end
    fprintf('   GO — capture starting NOW\n\n');
    t_capture_start = datetime('now');

    %% Capture loop
    fprintf('[4/4] Capturing... (xlsx writes deferred until after the sweep)\n');
    captured = struct();
    captured.tx_off = struct();
    captured.tx_on  = cell(n_stages, 1);

% Phase 0: TX_OFF -> Class 0
    fprintf('   [TX_OFF] Class-0 capture for %d s ...\n', TX_OFF_DURATION_S);
    [iq_off, n_off, NF_estimate] = capture_phase(rx, FRAME_LEN, K_RING, TX_OFF_DURATION_S);
    fprintf('     captured %d windows | mean power = %.2e (noise floor)\n', ...
            n_off, NF_estimate);
    captured.tx_off.iq         = iq_off;
    captured.tx_off.n          = n_off;
    captured.tx_off.mean_power = NF_estimate;

% Phases 1..N: TX_ON -> Class ON_CLASS
    for k = 1:n_stages
        gain = TX_GAIN_LIST(k);
        fprintf('   [TX_ON g=%2d dB] Class-%d capture for %d s ...\n', ...
                gain, ON_CLASS, DURATION_PER_GAIN_S);
        [iq_phase, n_phase, P_phase] = capture_phase(rx, FRAME_LEN, K_RING, DURATION_PER_GAIN_S);
        snr_dB = 10*log10(max(P_phase - NF_estimate, eps) / NF_estimate);
        fprintf('     captured %d windows | mean power = %.2e | SNR ~ %.1f dB\n', ...
                n_phase, P_phase, snr_dB);
        captured.tx_on{k}.iq         = iq_phase;
        captured.tx_on{k}.n          = n_phase;
        captured.tx_on{k}.mean_power = P_phase;
        captured.tx_on{k}.gain       = gain;
        if k < n_stages && INTERSTAGE_SILENCE_S > 0
            drain(rx, FRAME_LEN, INTERSTAGE_SILENCE_S);
        end
    end

    try, release(rx); catch, end
    t_capture_end = datetime('now');
    elapsed_s = seconds(t_capture_end - t_capture_start);
    fprintf('\n=== CAPTURE LOOP COMPLETE — saving files... ===\n');

    sweep_ok = check_sweep_quality(captured, TX_GAIN_LIST, NF_estimate);
    if ~sweep_ok
        fprintf('\n!!! Some checks failed. Files still saved — inspect carefully.\n');
    end

% Save xlsx (RX released; no real-time pressure)
    save_phase_xlsx(OUT_DIR, sprintf('%s_TX_OFF', CONTENT_TAG), ...
        captured.tx_off.iq, NF_estimate, RX_FC_HZ, RX_FS_HZ, RX_GAIN_DB, ...
        0, CONTENT, PROTOCOL);
    for k = 1:n_stages
        gain = TX_GAIN_LIST(k);
        sess_label = sprintf('%s_TX_ON_g%02d', CONTENT_TAG, gain);
        save_phase_xlsx(OUT_DIR, sess_label, captured.tx_on{k}.iq, NF_estimate, ...
                        RX_FC_HZ, RX_FS_HZ, RX_GAIN_DB, ON_CLASS, CONTENT, PROTOCOL);
    end
    fprintf('\n=== CAPTURE COMPLETE ===\n');
    fprintf('   Total elapsed: %.1f s (planned %.0f s)\n', elapsed_s, total_s);
    fprintf('   Output files in: %s\n', OUT_DIR);
    fprintf('     iq_%s_TX_OFF_*.xlsx        (scenario_class 0)\n', CONTENT_TAG);
    fprintf('     iq_%s_TX_ON_g*_*.xlsx      (scenario_class %d)\n', CONTENT_TAG, ON_CLASS);
    fprintf('\n   Run load_real_iq_for_ml.py on this directory to verify.\n');
end

function [windows, n_windows, mean_power] = capture_phase(rx, frame_len, k_ring, duration_s)
    ring = single(complex(zeros(frame_len, k_ring)));
    ring_idx = 1; ring_full = false;
    t0 = tic;
    while toc(t0) < duration_s
        try
            f = step(rx);
        catch ME
            warning('step() failed: %s', ME.message); continue;
        end
        if length(f) >= frame_len
            ring(:, ring_idx) = single(f(1:frame_len));
            ring_idx = ring_idx + 1;
            if ring_idx > k_ring, ring_idx = 1; ring_full = true; end
        end
    end
    if ring_full
        ring_ordered = [ring(:, ring_idx:end), ring(:, 1:ring_idx-1)];
    else
        ring_ordered = ring(:, 1:max(ring_idx-1, 1));
    end
    samples   = ring_ordered(:);
    n_windows = floor(length(samples) / 1024);
    if n_windows < 1
        windows = zeros(0, 1024, 'single'); mean_power = 0; return;
    end
    samples = samples(1:n_windows*1024);
    windows = reshape(samples, 1024, n_windows).';
    mean_power = double(mean(abs(windows(:)).^2));
end

function drain(rx, frame_len, duration_s) %#ok<INUSD>
    t0 = tic;
    while toc(t0) < duration_s
        try, step(rx); catch, end
    end
end

function save_phase_xlsx(out_dir, session_label, IQ, NF_power, fc, fs, gain, ...
                         scen_class, content, protocol)
%  Save IQ + metadata to .xlsx. Adds scenario_class (0/1/2). Keeps
%  detected_H1 = (scenario_class == 2) for backward compatibility.
    if isempty(IQ), fprintf('   (no windows for %s — skipped)\n', session_label); return; end
    N = size(IQ, 1);
    P_per_win = mean(abs(double(IQ)).^2, 2);
    snr_est   = 10 * log10(max(P_per_win, eps) / max(NF_power, eps));
    SCEN = scen_class * ones(N, 1);
    DET  = double(SCEN == 2);                 % binary back-compat
    col_meta = {'window_idx', 'scenario_class', 'detected_H1', 'snr_est_dB'};
    col_I    = arrayfun(@(k) sprintf('I_%d', k), 0:1023, 'UniformOutput', false);
    col_Q    = arrayfun(@(k) sprintf('Q_%d', k), 0:1023, 'UniformOutput', false);
    T = array2table([(1:N).', SCEN, DET, snr_est, ...
                     double(real(IQ)), double(imag(IQ))], ...
        'VariableNames', [col_meta, col_I, col_Q]);
    Meta = table( ...
        {datestr(now)}, {session_label}, {content}, {protocol}, ...
        fc, fs, gain, 1024, N, scen_class, ...
        sum(SCEN==0), sum(SCEN==1), sum(SCEN==2), ...
        'VariableNames', {'timestamp','session_label','content','protocol', ...
                          'center_freq_Hz','sample_rate_Hz','gain_dB', ...
                          'window_length','num_windows','scenario_class', ...
                          'num_class0','num_class1','num_class2'});
    ts    = datestr(now, 'yyyymmdd_HHMMSS');
    fname = fullfile(out_dir, sprintf('iq_%s_%s.xlsx', session_label, ts));
    try
        writetable(T,    fname, 'Sheet', 'IQ_windows');
        writetable(Meta, fname, 'Sheet', 'metadata');
        fprintf('     saved %s (%d windows, class %d)\n', fname, N, scen_class);
    catch ME
        warning('save failed for %s: %s', fname, ME.message);
    end
end

function ok = check_sweep_quality(captured, gain_list, NF)
    fprintf('\n==============================================================\n');
    fprintf(' SWEEP QUALITY CHECK\n');
    fprintf('==============================================================\n');
    n = length(gain_list);
    powers = zeros(n, 1);
    for k = 1:n, powers(k) = captured.tx_on{k}.mean_power; end
    fprintf('\n[1] Per-phase mean power:\n');
    fprintf('    %-10s : %.3e\n', 'TX_OFF', NF);
    for k = 1:n
        fprintf('    g=%-2d dB    : %.3e (%+.1f dB vs TX_OFF)\n', ...
                gain_list(k), powers(k), 10*log10(powers(k)/max(NF,eps)));
    end
    n_pass = 0; n_total = 0;
    fprintf('\n[2] Monotonicity (catches TX/RX sync drift):\n');
    upper_half = powers(ceil(n/2):end);
    n_up_inc = sum(diff(upper_half) > 0);
    n_up_total = length(upper_half) - 1;
    n_total = n_total + 1;
    if n_up_inc >= n_up_total - 1
        fprintf('    PASS — upper-half powers increase (%d/%d)\n', n_up_inc, n_up_total);
        n_pass = n_pass + 1;
    else
        fprintf('    FAIL — upper-half powers NOT monotonic (%d/%d).\n', n_up_inc, n_up_total);
        fprintf('           Symptom of TX/RX sync drift.\n');
    end
    fprintf('\n[3] Top SNR (signal must reach RX):\n');
    top_snr_dB = 10*log10(max(max(powers) - NF, eps) / max(NF, eps));
    n_total = n_total + 1;
    if top_snr_dB >= 15
        fprintf('    PASS — top SNR ~ %.1f dB\n', top_snr_dB); n_pass = n_pass + 1;
    elseif top_snr_dB >= 5
        fprintf('    WARN — top SNR only %.1f dB.\n', top_snr_dB); n_pass = n_pass + 1;
    else
        fprintf('    FAIL — top SNR %.1f dB. TX not reaching RX.\n', top_snr_dB);
    end
    fprintf('\n[4] TX_OFF noise-floor reasonableness:\n');
    n_below = sum(powers > NF * 1.5);
    if n_below >= n - 2
        fprintf('    PASS — %d/%d TX_ON phases above noise floor\n', n_below, n);
    elseif n_below >= n / 2
        fprintf('    WARN — only %d/%d above noise floor.\n', n_below, n);
    else
        fprintf('    FAIL — only %d/%d above noise floor.\n', n_below, n);
    end
    fprintf('\n[5] Saturation check:\n');
    iq_max = 0;
    for k = 1:n
        m = max(abs(double(captured.tx_on{k}.iq(:))));
        if m > iq_max, iq_max = m; end
    end
    if iq_max < 0.7
        fprintf('    PASS — peak |IQ| = %.3f (no saturation)\n', iq_max);
    elseif iq_max < 0.95
        fprintf('    WARN — peak |IQ| = %.3f (approaching full-scale)\n', iq_max);
    else
        fprintf('    FAIL — peak |IQ| = %.3f (clipping)\n', iq_max);
    end
    fprintf('\n--------------------------------------------------------------\n');
    if n_pass == n_total
        fprintf(' OVERALL: PASS  (critical checks: %d/%d)\n', n_pass, n_total);
        ok = true;
    else
        fprintf(' OVERALL: FAIL  (critical checks: %d/%d)\n', n_pass, n_total);
        ok = false;
    end
    fprintf('==============================================================\n');
end

function [platform, serial] = detect_usrp(preferred_serial)
    if nargin < 1, preferred_serial = ''; end
    platform = ''; serial = '';
    try
        devs = findsdru();
        if isempty(devs), fprintf('   findsdru returned no devices.\n'); return; end
        for k = 1:length(devs)
            fprintf('   [%d] Serial: %s | Platform: %s | IP: %s | Status: %s\n', ...
                k, devs(k).SerialNum, devs(k).Platform, ...
                devs(k).IPAddress, devs(k).Status);
        end
        if ~isempty(preferred_serial)
            for k = 1:length(devs)
                if strcmpi(devs(k).SerialNum, preferred_serial)
                    platform = devs(k).Platform; serial = devs(k).SerialNum;
                    fprintf('   >> Using PINNED serial: %s [%s]\n', ...
                            serial, platform);
                    return;
                end
            end
            fprintf(['   !! Pinned serial %s NOT found. Aborting so you ' ...
                     'do not capture on the wrong radio.\n'], preferred_serial);
            return;
        end
        for k = 1:length(devs)
            if strcmpi(devs(k).Status, 'UsrpDriverSuccess') || ...
               strcmpi(devs(k).Status, 'Success')
                platform = devs(k).Platform; serial = devs(k).SerialNum; return;
            end
        end
        platform = devs(1).Platform; serial = devs(1).SerialNum;
    catch ME
        fprintf('   findsdru error: %s\n', ME.message);
    end
end

function rx = create_receiver(platform, serial, fc, fs, gain, spf)
    rx = [];
    try
        rx = comm.SDRuReceiver( ...
            'Platform', platform, 'SerialNum', serial, ...
            'CenterFrequency', fc, 'Gain', gain, ...
            'BasebandSampleRate', fs, 'SamplesPerFrame', spf, ...
            'OutputDataType', 'double');
        fprintf('   Connected (BasebandSampleRate=%.0f Hz)\n', fs); return;
    catch errA
        fprintf('   BasebandSampleRate failed: %s\n', errA.message);
    end
    isB2xx = contains(platform, 'B2', 'IgnoreCase', true) || ...
             contains(platform, '2900', 'IgnoreCase', true);
    isN2xx = contains(platform, 'N2', 'IgnoreCase', true) || ...
             contains(platform, 'USRP2', 'IgnoreCase', true);
    if isB2xx
        if fs >= 15e6, master_clk = 40e6; else, master_clk = 20e6; end
    elseif isN2xx
        master_clk = 100e6;
    else
        master_clk = 100e6;
    end
    decim = max(2, min(512, round(master_clk / fs)));
    try
        rx = comm.SDRuReceiver( ...
            'Platform', platform, 'SerialNum', serial, ...
            'CenterFrequency', fc, 'Gain', gain, ...
            'MasterClockRate', master_clk, 'DecimationFactor', decim, ...
            'SamplesPerFrame', spf, 'OutputDataType', 'double');
        fprintf('   Connected (DecimationFactor=%d, MCR=%.0f MHz)\n', ...
                decim, master_clk/1e6);
    catch errB
        fprintf('   DecimationFactor failed: %s\n', errB.message);
    end
end
