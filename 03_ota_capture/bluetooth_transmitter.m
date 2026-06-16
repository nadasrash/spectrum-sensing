function bluetooth_transmitter()
%  TX GAIN SWEEP — 3-CLASS INTERFERENCE-AWARE VERSION (gap-free).
%  USRP-2900 / B210 / N2920 / N210 compatible.
%
%  Supports protocols: bluetooth | wifi | zigbee | lte
%
%  GAP-FREE EDITS (vs the previous version):
%    The continuous signals (WiFi OFDM, interferer noise) were underrunning
%    the radio: the per-frame datetime('now') check ate the 20 Msps time
%    budget, so ~30% of windows radiated nothing. Three fixes:
%      1) The transmit loops are now FRAME-COUNT based (no datetime in the
%         hot loop). The radio paces step() at the true sample rate, so a
%         fixed frame count = exactly the intended duration AND stays in
%         sync with the RX's fixed schedule.
%      2) FRAME_LEN raised 4096 -> 16384, so ~4x fewer step() calls/sec.
%      3) Waveforms shrunk (WiFi 100 packets, interferer 1000 segments) so
%         slicing stays in cache instead of thrashing an 800 MB array.
%
%  RUN PLAN (minimum, 4 runs — each run also yields a TX_OFF Class-0 block):
%    1) CONTENT='interferer'                       -> Class 1
%    2) CONTENT='target'    PROTOCOL='bluetooth'   -> Class 2 (BT)
%    3) CONTENT='target'    PROTOCOL='wifi'        -> Class 2 (WiFi)
%    4) CONTENT='target'    PROTOCOL='zigbee'      -> Class 2 (Zigbee)
%    OOD test (after main training data):
%    5) CONTENT='target'    PROTOCOL='lte'         -> Class 2 (LTE, OOD)
%
%  The receiver script must be set to the SAME CONTENT/PROTOCOL/gain list.
%  The receiver script also prints gain-calibration feedback to help you
%  catch wrong gain ranges within the first 30 seconds of a sweep.
%
%  Zewail City — CIE 599 Team 13. Run on the TX laptop only.

    % USER PARAMETERS
    CONTENT               = 'target';     % 'target' | 'interferer' | 'mixed'
    PROTOCOL              = 'lte';        % 'bluetooth' | 'wifi' | 'zigbee' | 'lte'
                                          %   (ignored when CONTENT='interferer')
    TX_FC_HZ              = 2.441e9;      % 2.4 GHz ISM centre
    TX_FS_HZ              = 20e6;         % Sample rate (matches synthetic dataset)
    TX_SERIAL             = '311634D';    % pin the TX USRP. '' = auto-detect first.
    TX_GAIN_LIST          = [40, 50];     % dB; sweep values (MATCH the receiver)
                                          %   For LTE OOD test: two points
                                          %   are enough to show generalization.
    DURATION_PER_GAIN_S   = 30;           % seconds per gain step
    TX_OFF_DURATION_S     = 30;           % seconds of silence at the start
    INTERSTAGE_SILENCE_S  = 2;            % brief silence between stages
    FRAME_LEN             = 16384;        % samples per USRP TX frame. Larger =
                                          %   fewer step() calls/sec = fewer
                                          %   underruns on continuous signals.
    INTERF_SEG_LEN        = 1024;         % per-segment length for the synthetic
                                          %   interferer (matches dataset window)
    INTERF_N_SEGMENTS     = 1000;         % distinct interferer segments. Kept
                                          %   small so the looped array stays in
                                          %   cache (continuous stream -> avoids
                                          %   underruns).
    MIX_SIR_DB_RANGE      = [-15 15];     % S4 target-to-interferer ratio range
    LOG_FILE              = 'sweep_log.mat';

    CONTENT  = lower(CONTENT);
    PROTOCOL = lower(PROTOCOL);
    if ~ismember(CONTENT, {'target','interferer','mixed'})
        error('CONTENT must be target | interferer | mixed. Got: %s', CONTENT);
    end
    if ~strcmp(CONTENT,'interferer') && ...
       ~ismember(PROTOCOL, {'bluetooth','wifi','zigbee','lte'})
        error('PROTOCOL must be bluetooth | wifi | zigbee | lte. Got: %s', PROTOCOL);
    end

    % Content tag used in filenames so the loader can assign the class:
    %   BT_TGT / WIFI_TGT / ZIGBEE_TGT / LTE_TGT  -> Class 2
    %   INTF                                       -> Class 1
    %   BT_MIX / WIFI_MIX / ZIGBEE_MIX / LTE_MIX   -> Class 2 (S4)
    proto_short = upper(strrep(PROTOCOL,'bluetooth','BT'));
    switch CONTENT
        case 'target',     CONTENT_TAG = sprintf('%s_TGT', proto_short);
        case 'interferer', CONTENT_TAG = 'INTF';
        case 'mixed',      CONTENT_TAG = sprintf('%s_MIX', proto_short);
    end

    fprintf('==================================================\n');
    fprintf(' TX GAIN SWEEP (3-class, gap-free)\n');
    fprintf(' Content             : %s\n', upper(CONTENT));
    if ~strcmp(CONTENT,'interferer')
        fprintf(' Protocol            : %s\n', upper(PROTOCOL));
    end
    fprintf(' Content tag         : %s\n', CONTENT_TAG);
    fprintf(' Centre freq         : %.3f GHz\n',  TX_FC_HZ/1e9);
    fprintf(' Sample rate         : %.0f Msps\n', TX_FS_HZ/1e6);
    fprintf(' TX gain values (dB) : %s\n', mat2str(TX_GAIN_LIST));
    fprintf(' Per-gain duration   : %d s\n', DURATION_PER_GAIN_S);
    fprintf(' TX_OFF duration     : %d s (Class-0 / noise floor)\n', TX_OFF_DURATION_S);
    n_stages = length(TX_GAIN_LIST);
    total_s  = TX_OFF_DURATION_S + n_stages * DURATION_PER_GAIN_S + ...
               n_stages * INTERSTAGE_SILENCE_S;
    fprintf(' Total sweep duration: %.0f s (= %.1f min)\n', total_s, total_s/60);
    fprintf('==================================================\n');

    schedule = build_schedule(TX_GAIN_LIST, DURATION_PER_GAIN_S, ...
                              TX_OFF_DURATION_S, INTERSTAGE_SILENCE_S);
    fprintf('\nSCHEDULE (offsets from sweep start):\n');
    for k = 1:height(schedule)
        s = schedule(k,:);
        fprintf('  [%6.1fs - %6.1fs]  %-8s  gain = %s dB\n', ...
                s.t_start_s, s.t_end_s, s.label{1}, num2str_or_dash(s.gain_dB));
    end
    fprintf('\n');

    %% Step 1: detect USRP
    fprintf('[1/4] Scanning for USRP...\n');
    [platform, serial] = detect_usrp(TX_SERIAL);
    if isempty(platform), fprintf('   No USRP found. Aborting.\n'); return; end

    %% Step 2: generate the TX waveform for this CONTENT
    fprintf('[2/4] Generating TX waveform (content = %s)...\n', upper(CONTENT));
    waveforms = generate_tx_waveform(CONTENT, PROTOCOL, TX_FS_HZ, ...
                    INTERF_SEG_LEN, INTERF_N_SEGMENTS, MIX_SIR_DB_RANGE);

    % Normalise to unit average power (same as the synthetic generator)
    waveforms = waveforms / sqrt(mean(abs(waveforms).^2));
    % Headroom so the DAC doesn't clip
    waveforms = 0.7 * waveforms;

    % Pad to a whole number of frames
    n_full    = floor(length(waveforms) / FRAME_LEN) * FRAME_LEN;
    waveforms = waveforms(1:n_full);
    n_frames  = n_full / FRAME_LEN;
    fprintf('   Waveform length: %d samples (%.2f ms, %d frames)\n', ...
            n_full, 1000*n_full/TX_FS_HZ, n_frames);

    %% Step 2.5: create the transmitter ONCE and warm it up
    %  Build the radio ONCE; gain is a tunable property so only tx.Gain
    %  changes per stage. The slow hardware bring-up happens during this
    %  warm-up, BEFORE the synchronised timeline begins.
    fprintf('[2.5] Creating transmitter and warming up the radio...\n');
    tx = create_transmitter(platform, serial, TX_FC_HZ, TX_FS_HZ, ...
                            TX_GAIN_LIST(1));
    if isempty(tx)
        fprintf('   ERROR: could not create transmitter. Aborting.\n');
        return;
    end
    % Warm-up: transmit a fixed number of frames (~2 s) with NO clock check
    % in the loop, so the FPGA load / USB negotiation completes now.
    warmup_frames = round(2.0 * TX_FS_HZ / FRAME_LEN);
    for f = 1:warmup_frames
        j = mod(f-1, n_frames) + 1;
        a = (j-1)*FRAME_LEN + 1; b = j*FRAME_LEN;
        step(tx, complex(waveforms(a:b)));
    end
    fprintf('   Radio ready. From here, NOT calling step() = silent\n');
    fprintf('   underflow (this is how TX_OFF and inter-stage gaps stay\n');
    fprintf('   silent without tearing down the radio).\n');

    %% Step 3: synchronise with receiver
    fprintf('\n[3/4] >>> START THE RECEIVER CAPTURE NOW <<<\n');
    fprintf('      Receiver CONTENT/PROTOCOL/gain list must match this run.\n');
    fprintf('      Then press ENTER here to begin the sweep.\n');
    pause;

    %% Step 4: run the sweep
    fprintf('[4/4] Sweep starting...\n');
    t_sweep_start = datetime('now');
    fprintf('   Sweep start time: %s\n\n', ...
            datestr(t_sweep_start, 'yyyy-mm-dd HH:MM:SS.FFF'));

    % Phase 0: TX_OFF (Class 0 / noise floor)
    fprintf('  [TX_OFF]  Class-0 / noise floor for %d s ...\n', TX_OFF_DURATION_S);
    pause(TX_OFF_DURATION_S);
    fprintf('     end at offset %.1f s\n\n', ...
            seconds(datetime('now') - t_sweep_start));

    % Number of frames that equals one stage's duration. The radio paces
    % step() at TX_FS_HZ, so this many frames takes exactly
    % DURATION_PER_GAIN_S seconds of wall-clock -> stays locked to the RX.
    frames_per_stage = round(DURATION_PER_GAIN_S * TX_FS_HZ / FRAME_LEN);

    % Phases 1..N: TX_ON at each gain
    actual_starts = nan(n_stages, 1);
    actual_ends   = nan(n_stages, 1);
    for k = 1:n_stages
        gain = TX_GAIN_LIST(k);
        fprintf('  [TX_ON]   gain = %2d dB for %d s ...\n', gain, DURATION_PER_GAIN_S);
        actual_starts(k) = seconds(datetime('now') - t_sweep_start);

        % Tunable gain change -- NO radio rebuild.
        tx.Gain = gain;

        % Frame-count transmit: NO datetime in the hot loop -> the loop is
        % fast enough to keep the radio buffer full -> no underruns.
        try
            for f = 1:frames_per_stage
                j = mod(f-1, n_frames) + 1;        % cycle through the waveform
                a = (j-1)*FRAME_LEN + 1;
                b =     j * FRAME_LEN;
                step(tx, complex(waveforms(a:b)));
            end
        catch ME
            fprintf('     transmit error: %s\n', ME.message);
        end

        actual_ends(k) = seconds(datetime('now') - t_sweep_start);
        fprintf('     end at offset %.1f s\n', actual_ends(k));

        if k < n_stages && INTERSTAGE_SILENCE_S > 0
            % Silence = stop calling step(); the USRP underflows (no signal
            % radiated). The radio is NOT released.
            fprintf('     silence for %d s\n\n', INTERSTAGE_SILENCE_S);
            pause(INTERSTAGE_SILENCE_S);
        else
            fprintf('\n');
        end
    end

    % Release the radio ONCE, after the entire sweep.
    try, release(tx); catch, end

    t_sweep_end = datetime('now');
    elapsed_s   = seconds(t_sweep_end - t_sweep_start);
    fprintf('=== SWEEP COMPLETE ===\n');
    fprintf('   Total elapsed: %.1f s\n', elapsed_s);

    %% Save schedule + actual timestamps
    sweep.content              = CONTENT;
    sweep.content_tag          = CONTENT_TAG;
    sweep.protocol             = PROTOCOL;
    sweep.tx_fc_hz             = TX_FC_HZ;
    sweep.tx_fs_hz             = TX_FS_HZ;
    sweep.gain_list_dB         = TX_GAIN_LIST;
    sweep.duration_per_gain_s  = DURATION_PER_GAIN_S;
    sweep.tx_off_duration_s    = TX_OFF_DURATION_S;
    sweep.interstage_silence_s = INTERSTAGE_SILENCE_S;
    sweep.schedule_planned     = schedule;
    sweep.actual_start_s       = actual_starts;
    sweep.actual_end_s         = actual_ends;
    sweep.t_sweep_start        = char(t_sweep_start);
    sweep.t_sweep_end          = char(t_sweep_end);
    sweep.elapsed_s            = elapsed_s;
    sweep.platform             = platform;
    sweep.serial               = serial;
    try
        save(LOG_FILE, '-struct', 'sweep');
        fprintf('   Schedule + timestamps saved to %s\n', LOG_FILE);
    catch ME
        fprintf('   Could not save log: %s\n', ME.message);
    end
end

function wf = generate_tx_waveform(content, protocol, fs, ...
                                   seg_len, n_seg, sir_range)
%  Dispatch on CONTENT:
%    'target'     -> clean protocol waveform (Class 2 / S3)
%    'interferer' -> synthetic non-target interferer (Class 1 / S2)
%    'mixed'      -> target + interferer combined (Class 2 / S4)
    switch content
        case 'target'
            wf = generate_protocol_waveform(protocol, fs);

        case 'interferer'
            wf = build_long_interferer(fs, seg_len, n_seg);

        case 'mixed'
            tgt = generate_protocol_waveform(protocol, fs);
            tgt = tgt / sqrt(mean(abs(tgt).^2));
            n_need = ceil(length(tgt) / seg_len);
            itf    = build_long_interferer(fs, seg_len, max(n_seg, n_need));
            itf    = itf(1:length(tgt));
            itf    = itf / sqrt(mean(abs(itf).^2));
            wf = zeros(size(tgt));
            for s0 = 1:seg_len:length(tgt)
                s1  = min(s0 + seg_len - 1, length(tgt));
                sir = sir_range(1) + diff(sir_range) * rand();   % dB
                wf(s0:s1) = tgt(s0:s1) + itf(s0:s1) * 10^(-sir/20);
            end
    end
end

function wf = generate_protocol_waveform(protocol, target_fs)
%  BT / WiFi / Zigbee / LTE waveform matching the synthetic dataset scripts.
    switch lower(protocol)
        case 'bluetooth'
            cfg            = bluetoothWaveformConfig;
            cfg.PacketType = '2-DH1';
            cfg.Mode       = 'EDR2M';
            num_packets    = 286;
            bt_channels_mhz = -9:1:9;
            wf = [];
            for i = 1:num_packets
                bits = randi([0,1], 144, 1);
                pkt  = bluetoothWaveformGenerator(bits, cfg);
                stop = find(abs(pkt) > 0, 1, 'last');
                if isempty(stop), continue; end
                pkt = pkt(1:stop);
                if abs(target_fs - 20e6) < 1
                    pkt = resample(pkt, 5, 2);
                end
                ch_offset_hz = bt_channels_mhz(randi(length(bt_channels_mhz))) * 1e6;
                n_pkt = (0:length(pkt)-1).';
                pkt = pkt .* exp(1j * 2 * pi * ch_offset_hz * n_pkt / target_fs);
                wf = [wf; pkt]; %#ok<AGROW>
            end

        case 'wifi'
            wifiCfg            = wlanHTConfig;
            wifiCfg.MCS        = 0;
            wifiCfg.PSDULength = 1024;
            numBits            = wifiCfg.PSDULength * 8;
            num_packets        = 100;   % small -> array stays in cache (no underruns)
            wf = [];
            for i = 1:num_packets
                bits = randi([0,1], numBits, 1);
                pkt  = wlanWaveformGenerator(bits, wifiCfg);
                stop = find(abs(pkt) > 0, 1, 'last');
                if ~isempty(stop), wf = [wf; pkt(1:stop)]; end %#ok<AGROW>
            end

        case 'zigbee'
            zigbeeCfg = lrwpanOQPSKConfig( ...
                Band=2450, PSDULength=127, SamplesPerChip=8);
            numBits     = 127 * 8;
            num_packets = 150;
            wf = [];
            for i = 1:num_packets
                bits = randi([0,1], numBits, 1);
                pkt  = lrwpanWaveformGenerator(bits, zigbeeCfg);
                stop = find(abs(pkt) > 0, 1, 'last');
                if ~isempty(stop), wf = [wf; pkt(1:stop)]; end %#ok<AGROW>
            end
            if abs(target_fs - 20e6) < 1, wf = resample(wf, 20, 16); end

        case 'lte'
            % LTE downlink Reference Measurement Channel (RMC).
            % R.5 = 5 MHz BW (25 resource blocks). Clearly different
            % bandwidth from trained WiFi (20 MHz). Tests OOD generalization.
            %
            % Other RMC options if you want a different OOD test:
            %   'R.4' = 1.4 MHz BW (6 RBs)  - very narrow
            %   'R.5' = 5 MHz BW (25 RBs)   - narrow (recommended for OOD)
            %   'R.6' = 10 MHz BW (50 RBs)  - medium
            %   'R.7' = 15 MHz BW (75 RBs)  - wide
            %   'R.8' = 20 MHz BW (100 RBs) - same width as trained WiFi
            rmc                = lteRMCDL('R.5');
            rmc.TotSubframes   = 100;   % 100 ms of signal data
            rmc.NCellID        = 0;

            % Generate the LTE waveform with random data bits
            num_bits = sum(rmc.PDSCH.TrBlkSizes);
            bits     = randi([0,1], num_bits, 1);
            [wf, ~, info] = lteRMCDLTool(rmc, bits);
            wf = wf(:,1);   % single antenna port

            % LTE base sample rate is bandwidth-dependent
            % (R.5 / 5 MHz -> 7.68 Msps). Resample to target_fs (20 Msps).
            lte_fs = info.SamplingRate;
            if abs(lte_fs - target_fs) > 1
                [P, Q] = rat(target_fs / lte_fs);
                wf = resample(wf, P, Q);
            end

        otherwise
            error('Unknown protocol: %s', protocol);
    end
end

function y = build_long_interferer(fs, seg_len, n_segments)
%  Concatenate n_segments independent non-target interferer segments,
%  each with fresh random bandwidth/centre offset.
    y = zeros(seg_len * n_segments, 1);
    for s = 1:n_segments
        a = (s-1)*seg_len + 1;
        b =     s*seg_len;
        y(a:b) = generate_nontarget_interferer(seg_len, fs);
    end
end

function y = generate_nontarget_interferer(N, fs)
%  Band-limited colored noise with random bandwidth and centre offset.
    bw_hz     = (1 + 8 * rand()) * 1e6;       % 1..9 MHz
    fc_offset = (rand() - 0.5) * 10e6;        % +/-5 MHz
    raw       = randn(N, 1) + 1j * randn(N, 1);
    n         = (0:N-1)';
    y         = raw .* exp(1j * 2 * pi * fc_offset * n / fs);
    avg_len   = max(2, round(fs / bw_hz));
    y         = filter(ones(avg_len,1)/avg_len, 1, y);
    y         = y / sqrt(mean(abs(y).^2));
end

function s = build_schedule(gains, dur, off_dur, gap)
    n = length(gains);
    rows = cell(1+n, 5);
    rows(1,:) = {'TX_OFF', NaN, 0, off_dur, 'class0'};
    t = off_dur;
    for k = 1:n
        rows(1+k,:) = {'TX_ON', gains(k), t, t + dur, 'class1or2'};
        t = t + dur + gap;
    end
    s = cell2table(rows, 'VariableNames', ...
        {'label','gain_dB','t_start_s','t_end_s','type'});
end

function s = num2str_or_dash(x)
    if isnan(x), s = '-'; else, s = num2str(x); end
end

function [platform, serial] = detect_usrp(preferred_serial)
    if nargin < 1, preferred_serial = ''; end
    platform = ''; serial = '';
    try
        devs = findsdru();
        if isempty(devs), fprintf('   findsdru returned no devices.\n'); return; end
        for k = 1:length(devs)
            fprintf('   [%d] Serial: %s | Platform: %s | IP: %s | Status: %s\n',...
                k, devs(k).SerialNum, devs(k).Platform, ...
                devs(k).IPAddress, devs(k).Status);
        end
        if ~isempty(preferred_serial)
            for k = 1:length(devs)
                if strcmpi(devs(k).SerialNum, preferred_serial)
                    platform = devs(k).Platform;
                    serial   = devs(k).SerialNum;
                    fprintf('   >> Using PINNED serial: %s [%s]\n', ...
                            serial, platform);
                    return;
                end
            end
            fprintf(['   !! Pinned serial %s NOT found among connected ' ...
                     'devices. Aborting so you do not capture on the ' ...
                     'wrong radio.\n'], preferred_serial);
            return;
        end
        for k = 1:length(devs)
            if strcmpi(devs(k).Status, 'UsrpDriverSuccess') || ...
               strcmpi(devs(k).Status, 'Success')
                platform = devs(k).Platform;
                serial   = devs(k).SerialNum;
                fprintf('   >> Selected: %s [%s]\n', serial, platform);
                return;
            end
        end
        platform = devs(1).Platform; serial = devs(1).SerialNum;
        fprintf('   >> Using first device: %s [%s]\n', serial, platform);
    catch ME
        fprintf('   findsdru error: %s\n', ME.message);
    end
end

function tx = create_transmitter(platform, serial, fc, fs, gain)
    tx = [];
    try
        tx = comm.SDRuTransmitter( ...
            'Platform', platform, 'SerialNum', serial, ...
            'CenterFrequency', fc, 'Gain', gain, ...
            'BasebandSampleRate', fs);
        fprintf('     Connected (BasebandSampleRate=%.0f Hz, gain=%d dB)\n', fs, gain);
        return;
    catch errA
        fprintf('     BasebandSampleRate failed: %s\n', errA.message);
    end
    isB2xx = contains(platform,'B2','IgnoreCase',true) || ...
             contains(platform,'2900','IgnoreCase',true);
    isN2xx = contains(platform,'N2','IgnoreCase',true) || ...
             contains(platform,'USRP2','IgnoreCase',true);
    if isB2xx
        if fs >= 15e6, master_clk = 40e6; else, master_clk = 20e6; end
    elseif isN2xx
        master_clk = 100e6;
    else
        master_clk = 100e6;
    end
    interp = max(2, min(512, round(master_clk / fs)));
    try
        tx = comm.SDRuTransmitter( ...
            'Platform', platform, 'SerialNum', serial, ...
            'CenterFrequency', fc, 'Gain', gain, ...
            'MasterClockRate', master_clk, 'InterpolationFactor', interp);
        fprintf('     Connected (InterpolationFactor=%d, MCR=%.0f MHz, gain=%d dB)\n', ...
                interp, master_clk/1e6, gain);
        return;
    catch errB
        fprintf('     InterpolationFactor failed: %s\n', errB.message);
    end
    fprintf('     ERROR: could not create transmitter.\n');
end
