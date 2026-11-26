function run_neural_monitor(scopeVisa, repo, opts)
%RUN_NEURAL_MONITOR Executa o trecho físico do caminho neural de pesquisa.
% Reusa o PHY do protótipo e uma VISA aberta. Não chama o inicializador
% do legado, não treina a rede e não executa Python dentro do MATLAB.
% No modo contínuo, o primeiro upload ocorre com AFG OFF; depois a saída
% permanece ligada entre capturas até encerrar.
arguments
    scopeVisa
    repo
    opts struct
end
required = {'host', 'modelSha256', 'outDir', 'confirmation', 'controlToken'};
for k = 1:numel(required)
    assert(isfield(opts, required{k}), 'Missing option: %s', required{k});
end
if ~isfield(opts, 'signals'), opts.signals = {'pulse_rate'}; end
allowedSignals = {'heart_rate', 'oxygen_saturation', 'pulse_rate'};
assert(iscellstr(opts.signals) && ~isempty(opts.signals) && ...
    all(ismember(opts.signals, allowedSignals)) && ...
    numel(unique(opts.signals)) == numel(opts.signals), 'Select distinct supported signals');
if isequal(opts.signals, {'pulse_rate'})
    assert(any(strcmp(opts.confirmation, {'CONFIRM_RESEARCH_PR_VLC_AND_GATEWAY', ...
        'CONFIRM_RESEARCH_MONITOR_VLC_AND_GATEWAY'})), 'Explicit research authorization required');
else
    assert(strcmp(opts.confirmation, 'CONFIRM_RESEARCH_MONITOR_VLC_AND_GATEWAY'), ...
        'Explicit multi-signal research authorization required');
end
if ~isfield(opts, 'seconds'), opts.seconds = 60; end
if ~isfield(opts, 'maxAgeSeconds'), opts.maxAgeSeconds = 2; end
if ~isfield(opts, 'controlPort'), opts.controlPort = 47651; end
if ~isfield(opts, 'afgMode'), opts.afgMode = 'continuous'; end
if ~isfield(opts, 'verbose'), opts.verbose = false; end
validateattributes(opts.verbose, {'logical', 'numeric'}, {'scalar', 'binary'});
opts.afgMode = validatestring(opts.afgMode, {'continuous', 'per_capture'});
validateattributes(opts.seconds, {'numeric'}, {'scalar', 'finite', 'positive', '<=', 3600});
assert(isa(scopeVisa, 'visa') && strcmpi(get(scopeVisa, 'Status'), 'open'), ...
    'An already-open VISA session is required');
assert(str2double(query(scopeVisa, 'AFG:OUTPUT:STATE?')) == 0, 'Start with AFG OFF');
safetyCleanup = onCleanup(@() turnOff(scopeVisa)); %#ok<NASGU>

% Reject stale class definitions rather than clearing the caller's workspace.
prototype = fullfile(repo, 'vlc-system-matlab-alarm-care-pro-scripts', 'src', 'main');
[loaded, ~] = inmem('-completenames');
for k = 1:numel(loaded)
    if contains(loaded{k}, 'Mdo3012Analyzer')
        assert(contains(loaded{k}, prototype) || ...
            contains(loaded{k}, fullfile(repo, 'equalizador_neural_2', 'matlab')), ...
            'Conflicting analyzer class loaded. Resolve paths before starting.');
    end
end
resolved = which('Mdo3012Analyzer');
assert(startsWith(resolved, [prototype filesep]), 'Expected verified prototype PHY on path');
assert(strcmpi(strtrim(query(scopeVisa, 'DATA:SOURCE?')), 'CH1'), 'CH1 required');
assert(str2double(query(scopeVisa, 'WFMOUTPRE:XINCR?')) == 1e-7, '10 MS/s required');
assert(str2double(query(scopeVisa, 'HORIZONTAL:RECORDLENGTH?')) == 10000, '10k points required');
assert(strcmpi(strtrim(query(scopeVisa, 'ACQUIRE:MODE?')), 'SAMPLE'), 'SAMPLE mode required');
assert(str2double(query(scopeVisa, 'ACQUIRE:STATE?')) == 1, 'Acquisition must be running');
assert(str2double(query(scopeVisa, 'CH1:BANDWIDTH?')) == 20e6, '20 MHz CH1 required');
assert(strcmpi(strtrim(query(scopeVisa, 'CH1:COUPLING?')), 'AC'), 'AC coupling required');
assert(str2double(query(scopeVisa, 'CH1:TERMINATION?')) == 1e6, '1 Mohm CH1 required');
assert(str2double(query(scopeVisa, 'CH1:SCALE?')) == .5, '500 mV/div CH1 required');
assert(strcmpi(strtrim(query(scopeVisa, 'AFG:FUNCTION?')), 'ARBITRARY'), 'Arbitrary AFG required');
assert(strcmpi(strtrim(query(scopeVisa, 'AFG:OUTPUT:LOAD:IMPEDANCE?')), 'HIGHZ'), 'Hi-Z required');
assert(str2double(query(scopeVisa, 'AFG:AMPLITUDE?')) == 1, '1 Vpp required');
assert(str2double(query(scopeVisa, 'AFG:OFFSET?')) == 0, 'Zero offset required');
assert(~isfolder(opts.outDir) && ~isfile(opts.outDir), 'Use a new output directory');
mkdir(opts.outDir);
codeDir = fullfile(opts.outDir, 'code');
mkdir(codeDir);
for name = {'run_neural_monitor', 'NeuralBridgeClient', 'NeuralAfgController', ...
        'ExistingVisaMdo3012Analyzer', ...
        'Mdo3012Analyzer', 'synchronize_capture_samples', 'SignalUtils', ...
        'ManchesterOokEncoder', 'ManchesterOokParameters'}
    source = which(name{1});
    assert(~isempty(source), 'Missing MATLAB helper: %s', name{1});
    copyfile(source, fullfile(codeDir, [name{1} '.m']));
end

matlabAudit = fullfile(opts.outDir, 'matlab_events.jsonl');
assert(~isfile(matlabAudit), 'MATLAB timing audit already exists');
startupTimer = tic;
bridge = NeuralBridgeClient(opts.controlPort, opts.controlToken);
% O token é só para a sessão local. A inicialização confere o contrato e
% o hash do modelo antes de aceitar observações do monitor.
startupTimings.matlab_ipc_connect_seconds = toc(startupTimer);
bridgeCleanup = onCleanup(@() bridge.close()); %#ok<NASGU>
startupTimer = tic;
bridge.initialize(opts.modelSha256, opts.outDir, opts.maxAgeSeconds, opts.signals);
startupTimings.matlab_initialize_rpc_seconds = toc(startupTimer);
startupTimer = tic;
bridge.start(opts.host);
startupTimings.matlab_start_listener_rpc_seconds = toc(startupTimer);
sessionRecord = struct('event', 'matlab_session_started', 'timing_schema', 'neural_latency_v1', ...
    'model_sha256', opts.modelSha256, 'afg_mode', opts.afgMode, 'verbose', logical(opts.verbose), ...
    'requested_seconds', opts.seconds, 'max_age_seconds', opts.maxAgeSeconds, 'timings', startupTimings);
sessionRecord.signals = opts.signals;
appendAudit(matlabAudit, sessionRecord);

analyzer = ExistingVisaMdo3012Analyzer(scopeVisa);
params = ManchesterOokParameters();
params.setBitRate(1e6);
encoder = ManchesterOokEncoder(params);
afg = NeuralAfgController(@(command) fprintf(scopeVisa, command), opts.afgMode);
afgCleanup = onCleanup(@() afg.close()); %#ok<NASGU>
fprintf('Research monitor live run: %s. No commands/HL7 ACK. Ctrl+C stops; verify AFG OFF.\n', ...
    strjoin(opts.signals, ', '));
fprintf('AFG mode: %s. Continuous mode uploads subsequent waveforms with output ON.\n', opts.afgMode);
runTimer = tic;
while toc(runTimer) < opts.seconds
    cycleTimer = tic;
    pollTimer = tic;
    requestJson = bridge.next_json();
    nextRpcSeconds = toc(pollTimer);
    jsonTimer = tic;
    request = jsondecode(char(requestJson));
    requestJsonSeconds = toc(jsonTimer);
    if ~isfield(request, 'tx_bits')
        pause(0.02);
        drawnow;
        continue;
    end
    tx_bits = double(request.tx_bits(:));
    rx_raw = []; rx_aligned = []; tx_samples = [];
    sync_info = struct('accepted', false);
    result = struct();
    status = 'error'; error_message = ''; stage = 'encode';
    bit_rate = 1e6; sps = 10; tx_sample_rate = 10e6; rx_sample_rate = NaN;
    started_at_utc = char(datetime('now', 'TimeZone', 'UTC'));
    matlab_timings = struct('matlab_next_rpc_seconds', nextRpcSeconds, ...
        'matlab_request_json_seconds', requestJsonSeconds, ...
        'matlab_baseband_seconds', NaN, 'matlab_upload_seconds', NaN, ...
        'matlab_acquisition_seconds', NaN, 'matlab_sync_seconds', NaN, ...
        'matlab_rx_json_seconds', NaN, 'matlab_receive_rpc_seconds', NaN, ...
        'matlab_cycle_seconds', NaN, 'matlab_capture_save_seconds', NaN);
    fatalError = [];
    timingField = 'matlab_baseband_seconds';
    stageTimer = tic;
    try
        % A entrada do Manchester já são os bits NC1: não acrescentar
        % o cabeçalho ASCII do caminho sem codec.
        tx = encoder.generateBaseBandSignal(tx_bits');
        tx_samples = double(tx.getSamples());
        assert(tx.getSampleRate() == 10e6 && numel(tx_bits) == 392, 'Unexpected TX');
        matlab_timings.(timingField) = toc(stageTimer);
        stage = 'upload';
        timingField = 'matlab_upload_seconds';
        stageTimer = tic;
        % First upload is OFF; subsequent uploads remain ON in continuous mode.
        analyzer.writeSamples(tx);
        matlab_timings.(timingField) = toc(stageTimer);
        stage = 'acquisition';
        timingField = 'matlab_acquisition_seconds';
        stageTimer = tic;
        afg.enable();
        pause(0.05);
        rx = analyzer.readSamples(1);
        afg.afterAcquire();
        rx_raw = double(rx.getSamples());
        rx_sample_rate = rx.getSampleRate();
        assert(rx_sample_rate == tx_sample_rate, 'RX sample rate changed');
        assert(~isempty(rx_raw) && all(isfinite(rx_raw)) && max(abs(rx_raw)) > 0, 'Invalid RX');
        matlab_timings.(timingField) = toc(stageTimer);
        stage = 'synchronization';
        timingField = 'matlab_sync_seconds';
        stageTimer = tic;
        normalized = SignalUtils.normalizeSignal(rx);
        % O TX dá a referência de sincronização e polaridade. O recorte
        % resultante continua sendo RX físico; só ele volta ao Python.
        [candidate, sync_info] = synchronize_capture_samples( ...
            tx_samples, normalized.getSamples(), .5);
        assert(sync_info.accepted, 'PHY synchronization rejected');
        rx_aligned = double(candidate);
        assert(numel(rx_aligned) == numel(tx_bits)*sps, 'Invalid aligned length');
        matlab_timings.(timingField) = toc(stageTimer);
        stage = 'rx_json';
        timingField = 'matlab_rx_json_seconds';
        stageTimer = tic;
        alignedJson = jsonencode(rx_aligned);
        matlab_timings.(timingField) = toc(stageTimer);
        stage = 'decode_and_gateway';
        timingField = 'matlab_receive_rpc_seconds';
        stageTimer = tic;
        result = jsondecode(char(bridge.receive_json(alignedJson)));
        matlab_timings.(timingField) = toc(stageTimer);
        status = 'ok'; % PHY accepted; codec/gateway results remain separate.
    catch ME
        matlab_timings.(timingField) = toc(stageTimer);
        if strcmp(opts.afgMode, 'per_capture')
            afg.afterAcquire();
        else
            % Preserve the failed capture, then terminate with output OFF.
            fatalError = ME;
        end
        try
            bridge.reject();
        catch
            % Preserve this capture even if IPC has failed; next poll fails closed.
        end
        error_message = [ME.identifier ': ' ME.message];
        warning('VLC:NeuralAttempt', 'Attempt %d failed at %s', request.message_id, stage);
    end
    matlab_timings.matlab_cycle_seconds = toc(cycleTimer);
    metadata_json = jsonencode(struct('message_id', request.message_id, 'signal', request.signal, ...
        'fragment_index', request.fragment_index, 'fragment_total', request.fragment_total, ...
        'model_sha256', opts.modelSha256, 'sync_mode', 'assisted_full_tx', ...
        'physical_profile', '1Mbps_10MSps_CH1_20MHz', 'afg_mode', opts.afgMode, 'delivery', result));
    filename = fullfile(opts.outDir, sprintf('message_%010d_p%02d.mat', ...
        request.message_id, request.fragment_index + 1));
    assert(~isfile(filename), 'Capture already exists');
    saveTimer = tic;
    % Preserva a evidência física, inclusive em falha, para recontar bits.
    % O tempo de salvar só fica conhecido após o save e vai ao JSONL MATLAB.
    save(filename, 'tx_bits', 'tx_samples', 'rx_raw', 'rx_aligned', ...
        'rx_sample_rate', 'tx_sample_rate', 'sps', 'bit_rate', 'sync_info', ...
        'status', 'stage', 'error_message', 'metadata_json', 'started_at_utc', 'matlab_timings', '-v7');
    matlab_timings.matlab_capture_save_seconds = toc(saveTimer);
    appendAudit(matlabAudit, struct('event', 'matlab_attempt', 'timing_schema', 'neural_latency_v1', ...
        'message_id', request.message_id, 'fragment_index', request.fragment_index, ...
        'signal', request.signal, 'status', status, 'stage', stage, 'timings', matlab_timings));
    if opts.verbose, disp(result); end
    if isfield(result, 'timings')
        fprintf('ID=%d %s codec=%d gateway=%d encoder=%s decoder=%s PC->TCP=%s\n', ...
            request.message_id, request.signal, result.codec_ok, result.gateway_write_ok, ...
            timingLabel(result.timings, 'encoder_seconds'), ...
            timingLabel(result.timings, 'decoder_seconds'), ...
            timingLabel(result.timings, 'pc_to_gateway_write_seconds'));
    else
        fprintf('ID=%d %s failed at %s\n', request.message_id, request.signal, stage);
    end
    if ~isempty(fatalError)
        rethrow(fatalError);
    end
    drawnow;
end
afg.close();
appendAudit(matlabAudit, struct('event', 'matlab_session_finished', ...
    'timing_schema', 'neural_latency_v1', 'run_seconds', toc(runTimer), ...
    'afg_off_requested', true));
disp(char(bridge.stats_json()));
end

function turnOff(session)
fprintf(session, 'AFG:OUTPUT:STATE OFF');
end

function appendAudit(path, record)
record.unix_time = posixtime(datetime('now', 'TimeZone', 'UTC'));
fid = fopen(path, 'a');
assert(fid ~= -1, 'Cannot open MATLAB timing audit');
cleanup = onCleanup(@() fclose(fid)); %#ok<NASGU>
fprintf(fid, '%s\n', jsonencode(record));
end

function label = timingLabel(timings, name)
value = timings.(name);
if isnumeric(value) && isscalar(value) && isfinite(value)
    label = sprintf('%.3f ms', value*1000);
else
    label = 'n/a';
end
end
