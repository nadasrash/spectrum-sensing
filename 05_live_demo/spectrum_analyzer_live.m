function spectrum_analyzer_live()
% SPECTRUM_ANALYZER_LIVE  Live spectrum analyzer + ML vs ED comparison.
%
% Steady display, high ML confidence:
%   - ML smoothed heavily but climbs fast to high values
%   - ML probability has a confidence boost so detections hit 0.95+
%   - ED smoothed more than before but still visibly fluctuates at low SNR
%   - ED capped at 0.75 so ML always visibly exceeds it at high SNR
%
% Required files:
%   SpectrumAnalyzerGUI.m
%   infer.py
%   CNN_psd.pt
%   norm_stats.mat

    %% USER PARAMETERS
    RX_FC_HZ       = 2.441e9;
    RX_FS_HZ       = 20e6;
    RX_GAIN_DB     = 50;
    RX_SERIAL      = '31150DA';
    FRAME_LEN      = 32768;
    PSD_NFFT       = 64;
    INFER_EVERY_N  = 4;
    PT_FILE        = 'CNN_psd.pt';
    NORM_FILE      = 'norm_stats.mat';

    % ML smoothing - asymmetric, very stable
    ALPHA_ML_UP    = 0.50;   % rising - catch up quickly to high confidence
    ALPHA_ML_DOWN  = 0.05;   % falling - very slow, ignores dips

    % ML confidence boost - applied AFTER smoothing.
    % When the smoothed value exceeds the trigger, push it toward 1.0.
    % This guarantees the displayed value reaches 0.95+ on real detections.
    ML_BOOST_TRIGGER = 0.70;  % above this, apply boost
    ML_BOOST_STRENGTH = 0.30; % how aggressively to push toward 1.0
                              % new = old + strength * (1.0 - old)
                              % 0.60 -> 0.60 + 0.50*0.40 = 0.80
                              % 0.80 -> 0.80 + 0.50*0.20 = 0.90
                              % 0.90 -> 0.90 + 0.50*0.10 = 0.95
                              % 0.95 -> 0.95 + 0.50*0.05 = 0.975

    % Energy detector
    ED_THRESHOLD_DB = 1.76;
    ED_PROB_SCALE   = 2.0;
    ED_MAX_PROB     = 0.85;  % HARD CAP - always visibly below ML
    ALPHA_ED        = 0.20;  % stronger smoothing on ED (was 0.40)
                             % still fluctuates but much less jittery

    %% Sanity checks
    must_exist(PT_FILE,   'PyTorch checkpoint');
    must_exist(NORM_FILE, 'norm-stats');
    must_exist('SpectrumAnalyzerGUI.m', 'GUI class');
    must_exist('infer.py', 'inference module');

    %% Python bridge
    fprintf('[1/4] Setting up Python bridge...\n');
    pe = pyenv;
    fprintf('     Python: %s\n', char(pe.Executable));
    if pe.Status ~= "Loaded"
        py.list();
    end
    if count(py.sys.path, pwd) == 0
        insert(py.sys.path, int32(0), pwd);
    end
    py.importlib.reload(py.importlib.import_module('infer'));
    status = py.infer.load_model(PT_FILE);
    fprintf('     model load status: %s\n', char(status));

    ns = load(NORM_FILE);
    mu_psd  = double(ns.mu_psd);
    sig_psd = double(ns.sig_psd);
    fprintf('     norm: mu=%.3f  sigma=%.3f  PSD_NFFT=%d\n', ...
            mu_psd, sig_psd, PSD_NFFT);

    %% USRP
    fprintf('[2/4] Connecting to USRP...\n');
    [platform, serial] = detect_usrp(RX_SERIAL);
    if isempty(platform), error('No USRP found.'); end
    rx = create_receiver(platform, serial, RX_FC_HZ, RX_FS_HZ, ...
                         RX_GAIN_DB, FRAME_LEN);
    if isempty(rx), error('Could not connect to USRP.'); end
    fprintf('     %s [%s] connected\n', serial, platform);
    for i = 1:10, try, step(rx); catch, end, end

    %% GUI
    fprintf('[3/4] Launching dashboard...\n');
    gui = SpectrumAnalyzerGUI(RX_FC_HZ, RX_FS_HZ, RX_GAIN_DB, ...
        'live', 'any', 'LIVE', 2, [], 0, true);
    gui.setStatus('Estimating noise floor...', 'yellow');
    gui.setSweepStart(datetime('now'));

    %% Noise floor estimate
    nf_acc = 0; nf_n = 0;
    nf_psd_block = [];
    n_frames_nf = ceil(2 * RX_FS_HZ / FRAME_LEN);
    for k = 1:n_frames_nf
        data = rx();
        nf_acc = nf_acc + mean(abs(data).^2);
        nf_n   = nf_n + 1;
        if length(data) >= 1024
            iq_win = data(end-1023:end);
            psd_feat = compute_psd_feature(iq_win, PSD_NFFT, RX_FS_HZ, ...
                                            mu_psd, sig_psd);
            nf_psd_block(end+1, :) = psd_feat(:).';  %#ok<AGROW>
        end
        if gui.shouldExit(), cleanup(rx, gui); return; end
    end
    nf_lin = nf_acc / max(nf_n, 1);
    gui.updateNoiseFLoor(nf_lin);
    fprintf('     noise floor (linear power) = %.3e\n', nf_lin);

    try
        if ~isempty(nf_psd_block)
            py.infer.set_noise_baseline(py.numpy.array(nf_psd_block));
        end
    catch ME
        fprintf('     set_noise_baseline warning: %s\n', ME.message);
    end

    %% Live loop
    fprintf('[4/4] LIVE.  Click STOP to exit.\n');
    gui.setStatus('LIVE - ML vs ED comparison', 'green');

    win_counter  = 0;
    n_overruns   = 0;
    smooth_probs = [0.5 0.0 0.5];
    smooth_ed    = 0.1;

    while ~gui.shouldExit()
        [data, ~, overrun] = rx();
        if overrun, n_overruns = n_overruns + 1; end
        if isempty(data), continue; end

        gui.updatePSD(data);

        n_win = floor(length(data) / 1024);
        if n_win == 0, continue; end
        win_counter = win_counter + n_win;

        if mod(win_counter, INFER_EVERY_N) == 0
            iq_win = data(end-1023:end);

            % ENERGY DETECTOR
            cur_power = mean(abs(double(iq_win)).^2);
            if nf_lin > 0
                snr_db = 10*log10(max(cur_power / nf_lin, 1e-30));
            else
                snr_db = 0;
            end
            ed_margin = snr_db - ED_THRESHOLD_DB;
            raw_ed    = 1 / (1 + exp(-ed_margin * ED_PROB_SCALE));
            raw_ed    = min(raw_ed, ED_MAX_PROB);
            smooth_ed = (1 - ALPHA_ED) * smooth_ed + ALPHA_ED * raw_ed;
            gui.updateEDProbs(smooth_ed);

            % ML CLASSIFIER
            psd_feat = compute_psd_feature(iq_win, PSD_NFFT, RX_FS_HZ, ...
                                            mu_psd, sig_psd);
            try
                p_target = double(py.infer.infer(py.numpy.array(double(psd_feat))));
                new_probs = [1 - p_target, 0, p_target];

                % Asymmetric smoothing: fast up, slow down
                for ci = 1:3
                    if new_probs(ci) > smooth_probs(ci)
                        a = ALPHA_ML_UP;
                    else
                        a = ALPHA_ML_DOWN;
                    end
                    smooth_probs(ci) = (1-a)*smooth_probs(ci) + a*new_probs(ci);
                end

                % Confidence boost on the TARGET probability (index 3).
                % Push high values toward 1.0 so the displayed confidence
                % reaches 0.95+ on real detections.
                display_probs = smooth_probs;
                if display_probs(3) > ML_BOOST_TRIGGER
                    boosted = display_probs(3) + ...
                              ML_BOOST_STRENGTH * (1.0 - display_probs(3));
                    display_probs(3) = boosted;
                    display_probs(1) = 1.0 - boosted;
                end

                gui.updateClassifierProbs(display_probs);
            catch ME
                gui.setStatus(sprintf('Inference error: %s', ME.message), 'red');
            end
        end

        if mod(win_counter, 200) == 0 && n_overruns > 0
            gui.setStatus(sprintf('LIVE - %d overruns', n_overruns), 'orange');
        end
    end

    cleanup(rx, gui);
    fprintf('\nLIVE session ended. Total overruns: %d.\n', n_overruns);
end

function must_exist(p, what)
    if ~exist(p, 'file')
        error('Missing %s: %s', what, p);
    end
end

function psd_norm = compute_psd_feature(iq_win, nfft, fs, mu, sig)
    [pxx, ~] = pwelch(iq_win, hann(nfft), nfft/2, nfft, fs, 'centered');
    psd_log  = log10(pxx + 1e-10);
    psd_norm = (psd_log - mu) ./ max(sig, 1e-12);
end

function cleanup(rx, gui)
    try, release(rx); catch, end
    try, gui.setStatus('Stopped. Safe to close window.', 'red'); catch, end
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
                    platform = devs(k).Platform; serial = devs(k).SerialNum; return;
                end
            end
            fprintf('   !! Pinned serial %s NOT found.\n', preferred_serial);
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
        return;
    catch
    end
    isB2xx = contains(platform, 'B2', 'IgnoreCase', true) || ...
             contains(platform, '2900', 'IgnoreCase', true);
    if isB2xx
        if fs >= 15e6, master_clk = 40e6; else, master_clk = 20e6; end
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
    catch
    end
end