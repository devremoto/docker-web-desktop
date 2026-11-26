const Docker = require('dockerode');
const { exec } = require('child_process');
const { promisify } = require('util');
const axios = require('axios');
const execAsync = promisify(exec);

const ENV_VAR_NAME_PATTERN = /^[A-Za-z_][A-Za-z0-9_]*$/;
const EXCLUDED_WSL_DISTROS = new Set(['docker-desktop', 'docker-desktop-data']);

function filterPublicWslDistros(distros = []) {
    return distros
        .map(name => (typeof name === 'string' ? name.trim() : ''))
        .filter(Boolean)
        .filter(name => !EXCLUDED_WSL_DISTROS.has(name.toLowerCase()));
}

function shellQuote(value) {
    return `'${String(value).replace(/'/g, `'"'"'`)}'`;
}

function pruneUndefined(value) {
    if (Array.isArray(value)) {
        return value
            .map(pruneUndefined)
            .filter(item => item !== undefined);
    }

    if (value && typeof value === 'object') {
        const entries = Object.entries(value)
            .map(([key, item]) => [key, pruneUndefined(item)])
            .filter(([, item]) => item !== undefined);

        return entries.length > 0 ? Object.fromEntries(entries) : undefined;
    }

    return value === undefined ? undefined : value;
}

function pickDefined(source, keys) {
    const result = {};
    keys.forEach((key) => {
        if (source[key] !== undefined) {
            result[key] = source[key];
        }
    });
    return result;
}

class DockerService {
    constructor(options = {}) {

        this.source = options.source || 'local';
        this.wslDistro = options.wslDistro || process.env.DOCKER_WSL_DISTRO || process.env.WSL_DISTRO || '';
        this.isWsl2 = options.source === 'wsl2';
        this.wslHostBridgeBaseUrl = options.wslHostBridgeBaseUrl || process.env.WSL_HOST_BRIDGE_BASE_URL || '';

        // Allow custom Docker connection (for WSL2, etc)
        if (this.isWsl2) {
            const host = options.wslHost || process.env.DOCKER_WSL_HOST || '127.0.0.1';
            const port = options.wslPort || process.env.DOCKER_WSL_PORT || 2375;
            // For WSL2, prefer direct Docker API access via TCP and fallback to WSL CLI.
            this.docker = new Docker({ host, port });
            this.useWSL = true;
        } else if (options.dockerOptions) {
            this.docker = new Docker(options.dockerOptions);
            this.useWSL = false;
        } else if (process.env.DOCKER_HOST) {
            // DOCKER_HOST (e.g. tcp://127.0.0.1:2375 set by install.cmd for the WSL engine) wins over the default socket
            this.docker = new Docker();
            this.useWSL = false;
        } else {
            // Default: local Docker Desktop
            this.docker = new Docker({
                socketPath: process.platform === 'win32' ? '\\\\.\\pipe\\docker_engine' : '/var/run/docker.sock'
            });
            this.useWSL = false;
        }
    }

    async executeWSLDockerCommand(command) {
        try {
            const bridgeOutput = await this.executeWSLDockerCommandViaHostBridge(command);
            if (bridgeOutput !== null) {
                return bridgeOutput;
            }

            const canUseWsl = await this.commandExists('wsl');

            if (!canUseWsl) {
                throw new Error('WSL CLI is not available in this backend runtime. Start scripts/start-wsl-host-bridge.ps1 on the host to enable WSL operations from Dockerized backend.');
            }

            //check if wslDistro is docker-desktop or docker-desktop-data and call docker directly
            if (this.wslDistro === 'docker-desktop' || this.wslDistro === 'docker-desktop-data') {
                const { stdout, stderr } = await execAsync(`docker ${command}`);
                if (stderr && !stderr.includes('WARNING')) {
                    console.warn('WSL Docker command warning:', stderr);
                }
                return stdout;
            }

            const runWithDefaultDistro = () => {
                const commandStr = `wsl docker ${command}`;
                return execAsync(commandStr);
            };

            const runWithExplicitDistro = () => {
                const distro = this.wslDistro.replace(/"/g, '');
                const commandStr = `wsl -d ${distro} docker ${command}`;
                return execAsync(commandStr);
            };

            let result;
            if (this.wslDistro) {
                try {
                    result = await runWithExplicitDistro();
                } catch (explicitError) {
                    // Fallback to default distro when configured distro does not exist.
                    if (explicitError.message && explicitError.message.includes('WSL_E_DISTRO_NOT_FOUND')) {
                        result = await runWithDefaultDistro();
                    } else {
                        throw explicitError;
                    }
                }
            } else {
                result = await runWithDefaultDistro();
            }

            const { stdout, stderr } = result;
            if (stderr && !stderr.includes('WARNING')) {
                console.warn('WSL Docker command warning:', stderr);
            }
            return stdout;
        } catch (error) {
            // Check if Docker is not installed in WSL2
            if (error.message.includes('command not found') || error.message.includes('docker: not found')) {
                throw new Error('Docker is not installed in WSL2 Ubuntu. Please install Docker inside WSL2 or use Local Docker.');
            }
            throw new Error(`WSL Docker command failed: ${error.message}`);
        }
    }

    async executeWSLDockerCommandViaHostBridge(command) {
        if (!this.wslHostBridgeBaseUrl) {
            return null;
        }

        const response = await axios.post(`${this.wslHostBridgeBaseUrl}/wsl/docker-exec`, {
            command,
            distro: this.wslDistro || undefined
        }, {
            timeout: 30000
        });

        const payload = response.data || {};
        if (!payload.success) {
            throw new Error(payload.stderr || payload.stdout || payload.error || 'Host WSL bridge command failed');
        }

        return payload.stdout || '';
    }

    async commandExists(commandName) {
        const lookupCommand = process.platform === 'win32'
            ? `where ${commandName}`
            : `command -v ${commandName}`;

        try {
            await execAsync(lookupCommand);
            return true;
        } catch (_) {
            return false;
        }
    }

    // Factory for source selection
    static forSource(source) {
        return new DockerService({ source });
    }

    async getContainers(all = true) {
        try {
            if (this.isWsl2 && !this.useWSL) {
                try {
                    const containers = await this.docker.listContainers({ all });

                    const enhancedContainers = await Promise.all(
                        containers.map(async (container) => {
                            try {
                                const containerObj = this.docker.getContainer(container.Id);
                                const inspectData = await containerObj.inspect();

                                return {
                                    ...container,
                                    Labels: inspectData.Config.Labels || {},
                                    NetworkSettings: inspectData.NetworkSettings || {}
                                };
                            } catch (error) {
                                console.warn(`Failed to inspect container ${container.Id}:`, error.message);
                                return container;
                            }
                        })
                    );

                    return enhancedContainers;
                } catch (error) {
                    if (error.message && (error.message.includes('ECONNREFUSED') || error.message.includes('ECONNRESET') || error.message.includes('ENOTFOUND') || error.message.includes('UNKNOWN') || error.message.includes('EACCES'))) {
                        console.warn('WSL2 dockerode TCP connection failed, falling back to WSL CLI:', error.message);
                        this.useWSL = true;
                    } else {
                        throw error;
                    }
                }
            }

            if (this.useWSL) {
                // Use WSL Docker CLI
                const allFlag = all ? '-a' : '';
                const output = await this.executeWSLDockerCommand(`ps ${allFlag} --format '{{json .}}'`);

                // Split by }{ pattern to handle concatenated JSON objects
                let jsonStrings = output.trim();
                if (jsonStrings.includes('}{')) {
                    jsonStrings = jsonStrings.replace(/\}\{/g, '}\n{');
                }

                const lines = jsonStrings.split('\n').filter(line => line.trim());
                const containers = lines.map(line => {
                    try {
                        const parsed = JSON.parse(line.trim());
                        // Convert CLI format to Docker API format
                        return {
                            Id: parsed.ID,
                            Names: [parsed.Names.startsWith('/') ? parsed.Names : '/' + parsed.Names],
                            Image: parsed.Image,
                            ImageID: parsed.Image,
                            Command: parsed.Command,
                            Created: parsed.CreatedAt,
                            State: parsed.State,
                            Status: parsed.Status,
                            Ports: this.parsePorts(parsed.Ports),
                            Labels: {},
                            NetworkSettings: {}
                        };
                    } catch (error) {
                        console.warn('Failed to parse container line:', line, error);
                        return null;
                    }
                }).filter(c => c !== null);

                // Enhance with inspect data for grouping (compose labels, networks, mounts)
                const enhanced = await Promise.all(
                    containers.map(async (container) => {
                        try {
                            const inspectOut = await this.executeWSLDockerCommand(`inspect ${container.Id} --format '{{json .}}'`);
                            // Handle potential concatenated output (rare for single inspect)
                            const trimmed = inspectOut.trim();
                            const inspectJson = JSON.parse(trimmed);

                            return {
                                ...container,
                                Labels: (inspectJson.Config && inspectJson.Config.Labels) || {},
                                NetworkSettings: inspectJson.NetworkSettings || {},
                                Mounts: inspectJson.Mounts || [],
                                HostConfig: inspectJson.HostConfig || {}
                            };
                        } catch (err) {
                            console.warn(`WSL inspect failed for ${container.Id}:`, err.message);
                            return container;
                        }
                    })
                );

                return enhanced;
            }

            const containers = await this.docker.listContainers({ all });

            // Enhance containers with inspect data for better grouping
            const enhancedContainers = await Promise.all(
                containers.map(async (container) => {
                    try {
                        const containerObj = this.docker.getContainer(container.Id);
                        const inspectData = await containerObj.inspect();

                        return {
                            ...container,
                            Labels: inspectData.Config.Labels || {},
                            NetworkSettings: inspectData.NetworkSettings || {}
                        };
                    } catch (error) {
                        // If inspect fails, return original container data
                        console.warn(`Failed to inspect container ${container.Id}:`, error.message);
                        return container;
                    }
                })
            );

            return enhancedContainers;
        } catch (error) {
            throw new Error(`Failed to get containers: ${error.message}`);
        }
    }

    parsePorts(portsStr) {
        // Parse Docker CLI ports format like "0.0.0.0:8080->80/tcp"
        if (!portsStr) return [];

        return portsStr.split(',').map(p => p.trim()).filter(p => p).map(portMapping => {
            const match = portMapping.match(/(?:([^:]+):)?(\d+)->(\d+)\/(\w+)/);
            if (match) {
                return {
                    IP: match[1] || '0.0.0.0',
                    PrivatePort: parseInt(match[3]),
                    PublicPort: parseInt(match[2]),
                    Type: match[4]
                };
            }
            return null;
        }).filter(p => p !== null);
    }

    async getContainer(id) {
        try {
            const container = this.docker.getContainer(id);
            const info = await container.inspect();
            return info;
        } catch (error) {
            throw new Error(`Failed to get container ${id}: ${error.message}`);
        }
    }

    async startContainer(id) {
        try {
            if (this.useWSL) {
                await this.executeWSLDockerCommand(`start ${id}`);
                return { success: true, message: `Container ${id} started (WSL2)` };
            }
            const container = this.docker.getContainer(id);
            await container.start();
            return { success: true, message: `Container ${id} started` };
        } catch (error) {
            throw new Error(`Failed to start container ${id}: ${error.message}`);
        }
    }

    async stopContainer(id) {
        try {
            if (this.useWSL) {
                await this.executeWSLDockerCommand(`stop ${id}`);
                return { success: true, message: `Container ${id} stopped (WSL2)` };
            }
            const container = this.docker.getContainer(id);
            await container.stop();
            return { success: true, message: `Container ${id} stopped` };
        } catch (error) {
            throw new Error(`Failed to stop container ${id}: ${error.message}`);
        }
    }

    async removeContainer(id, force = false) {
        try {
            if (this.useWSL) {
                const forceFlag = force ? '-f ' : '';
                await this.executeWSLDockerCommand(`rm ${forceFlag}${id}`);
                return { success: true, message: `Container ${id} removed (WSL2)` };
            }
            const container = this.docker.getContainer(id);
            await container.remove({ force });
            return { success: true, message: `Container ${id} removed` };
        } catch (error) {
            throw new Error(`Failed to remove container ${id}: ${error.message}`);
        }
    }

    async getContainerLogs(id, tail = 100) {
        try {
            if (this.useWSL) {
                const stdout = await this.executeWSLDockerCommand(`logs --tail ${tail} --timestamps ${id}`);
                // Clean control characters similar to local
                let logString = stdout.toString('utf8');
                logString = logString.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '');
                return logString;
            }
            const container = this.docker.getContainer(id);
            const logs = await container.logs({
                stdout: true,
                stderr: true,
                tail: tail,
                timestamps: true
            });

            // Convert buffer to string
            let logString = logs.toString('utf8');

            // Remove Docker multiplexed stream headers (8-byte headers)
            logString = logString.replace(/[\u0001\u0002][\u0000]{3}[\u0000-\uFFFF]{4}/g, '');
            logString = logString.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '');
            return logString;
        } catch (error) {
            throw new Error(`Failed to get logs for container ${id}: ${error.message}`);
        }
    }

    async inspectContainer(id) {
        try {
            if (this.useWSL) {
                const out = await this.executeWSLDockerCommand(`inspect ${id} --format '{{json .}}'`);
                return JSON.parse(out.trim());
            }
            const container = this.docker.getContainer(id);
            const inspection = await container.inspect();
            return inspection;
        } catch (error) {
            throw new Error(`Failed to inspect container ${id}: ${error.message}`);
        }
    }

    async getContainerStats(id) {
        try {
            if (this.useWSL) {
                const out = await this.executeWSLDockerCommand(`stats ${id} --no-stream --format '{{json .}}'`);
                const data = JSON.parse(out.trim());
                const cpuPercentage = parseFloat((data.CPUPerc || '0').replace('%', '')) || 0;
                const memoryPercentage = parseFloat((data.MemPerc || '0').replace('%', '')) || 0;
                const [memUsedStr, memLimitStr] = (data.MemUsage || '0 / 0').split('/').map(s => s.trim());
                const networkParts = (data.NetIO || '0 / 0').split('/').map(s => s.trim());
                const blockParts = (data.BlockIO || '0 / 0').split('/').map(s => s.trim());

                const memoryUsage = this.parseHumanBytes(memUsedStr);
                const memoryLimit = this.parseHumanBytes(memLimitStr);
                const networkRx = this.parseHumanBytes(networkParts[0] || '0');
                const networkTx = this.parseHumanBytes(networkParts[1] || '0');
                const blockRead = this.parseHumanBytes(blockParts[0] || '0');
                const blockWrite = this.parseHumanBytes(blockParts[1] || '0');

                return {
                    cpuPercentage: cpuPercentage.toFixed(2),
                    memoryPercentage: memoryPercentage.toFixed(2),
                    memoryUsage,
                    memoryLimit,
                    networkRx,
                    networkTx,
                    blockRead,
                    blockWrite
                };
            }

            const container = this.docker.getContainer(id);
            const stats = await container.stats({ stream: false });
            const cpuDelta = stats.cpu_stats.cpu_usage.total_usage - stats.precpu_stats.cpu_usage.total_usage;
            const systemDelta = stats.cpu_stats.system_cpu_usage - stats.precpu_stats.system_cpu_usage;
            const numCpus = stats.cpu_stats.online_cpus || 1;
            const cpuPercentage = (cpuDelta / systemDelta) * numCpus * 100.0;
            const memoryUsage = stats.memory_stats.usage || 0;
            const memoryLimit = stats.memory_stats.limit || 0;
            const memoryPercentage = memoryLimit > 0 ? (memoryUsage / memoryLimit) * 100.0 : 0;
            let networkRx = 0;
            let networkTx = 0;
            if (stats.networks) {
                Object.values(stats.networks).forEach(network => {
                    networkRx += network.rx_bytes || 0;
                    networkTx += network.tx_bytes || 0;
                });
            }
            let blockRead = 0;
            let blockWrite = 0;
            if (stats.blkio_stats && stats.blkio_stats.io_service_bytes_recursive) {
                stats.blkio_stats.io_service_bytes_recursive.forEach(item => {
                    if (item.op === 'Read') blockRead += item.value;
                    if (item.op === 'Write') blockWrite += item.value;
                });
            }
            return {
                cpuPercentage: cpuPercentage.toFixed(2),
                memoryPercentage: memoryPercentage.toFixed(2),
                memoryUsage: memoryUsage,
                memoryLimit: memoryLimit,
                networkRx: networkRx,
                networkTx: networkTx,
                blockRead: blockRead,
                blockWrite: blockWrite
            };
        } catch (error) {
            throw new Error(`Failed to get stats for container ${id}: ${error.message}`);
        }
    }

    async getContainerFiles(id, path = '/') {
        try {
            if (this.useWSL) {
                const stdout = await this.executeWSLDockerCommand(`exec ${id} ls -la --time-style=iso ${path}`);
                const files = this.parseFileList(stdout);
                return files;
            }
            const container = this.docker.getContainer(id);
            const exec = await container.exec({
                Cmd: ['ls', '-la', '--time-style=iso', path],
                AttachStdout: true,
                AttachStderr: true
            });
            const stream = await exec.start({ hijack: true, stdin: false });
            return new Promise((resolve, reject) => {
                let output = '';
                stream.on('data', (chunk) => { output += chunk.toString(); });
                stream.on('end', () => {
                    try { resolve(this.parseFileList(output)); } catch (error) { reject(error); }
                });
                stream.on('error', reject);
            });
        } catch (error) {
            throw new Error(`Failed to get files for container ${id}: ${error.message}`);
        }
    }

    parseFileList(output) {
        const lines = output.split('\n').filter(line => line.trim());
        const files = [];

        lines.forEach(line => {
            // Skip total line and empty lines
            if (line.startsWith('total') || !line.trim()) return;

            // Parse ls -la output
            const parts = line.split(/\s+/);
            if (parts.length < 9) return;

            const permissions = parts[0];
            const size = parseInt(parts[4]) || 0;
            const date = parts[5] + ' ' + parts[6];
            const name = parts.slice(8).join(' ');

            // Skip . and .. entries
            if (name === '.' || name === '..') return;

            const isDirectory = permissions.startsWith('d');

            files.push({
                name: name,
                type: isDirectory ? 'directory' : 'file',
                size: isDirectory ? 0 : size,
                modified: date,
                permissions: permissions
            });
        });

        return files;
    }

    async downloadContainerFile(id, filePath) {
        try {
            const container = this.docker.getContainer(id);
            const stream = await container.getArchive({ path: filePath });
            return stream;
        } catch (error) {
            throw new Error(`Failed to download file ${filePath} from container ${id}: ${error.message}`);
        }
    }

    mergeEnvironmentVariables(envList = [], key, value) {
        const prefix = `${key}=`;
        const nextEntry = `${key}=${value}`;
        const filtered = envList.filter(entry => !entry.startsWith(prefix));
        filtered.push(nextEntry);
        return filtered;
    }

    buildShellProfileScript(key, value) {
        const exportLine = `export ${key}=${shellQuote(value)}`;
        const successMessage = `Saved ${key} for future shell sessions inside the container.`;
        const errorMessage = `No writable shell profile was found for ${key}. Recreate the container if the application process needs this variable.`;

        return [
            'target_file=""',
            'if [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then',
            '  candidate="$HOME/.profile"',
            '  touch "$candidate" 2>/dev/null || true',
            '  if [ -w "$candidate" ]; then',
            '    target_file="$candidate"',
            '  fi',
            'fi',
            'if [ -z "$target_file" ] && [ -d /etc/profile.d ]; then',
            '  candidate="/etc/profile.d/docker-web-desktop-env.sh"',
            '  touch "$candidate" 2>/dev/null || true',
            '  chmod 0644 "$candidate" 2>/dev/null || true',
            '  if [ -w "$candidate" ]; then',
            '    target_file="$candidate"',
            '  fi',
            'fi',
            'if [ -z "$target_file" ]; then',
            `  printf '%s\\n' ${shellQuote(errorMessage)} >&2`,
            '  exit 1',
            'fi',
            `printf '%s\\n' ${shellQuote(exportLine)} >> "$target_file"`,
            `printf '%s\\n' ${shellQuote(successMessage)}`,
            'printf "Profile file: %s\\n" "$target_file"'
        ].join('\n');
    }

    async execShellInContainer(id, script) {
        const container = this.docker.getContainer(id);
        const exec = await container.exec({
            Cmd: ['sh', '-lc', script],
            AttachStdout: true,
            AttachStderr: true
        });
        const stream = await exec.start({ hijack: true, stdin: false });

        return new Promise((resolve, reject) => {
            let output = '';
            stream.on('data', (chunk) => {
                output += chunk.toString();
            });
            stream.on('end', async () => {
                try {
                    const execInfo = await exec.inspect();
                    output = output.replace(/[\u0001\u0002][\u0000]{3}[\u0000-\uFFFF]{4}/g, '');
                    output = output.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '');

                    if (execInfo.ExitCode && execInfo.ExitCode !== 0) {
                        reject(new Error(output.trim() || `Shell execution failed with exit code ${execInfo.ExitCode}`));
                        return;
                    }

                    resolve(output.trim());
                } catch (error) {
                    reject(error);
                }
            });
            stream.on('error', reject);
        });
    }

    async setContainerEnvironmentVariableInShellProfile(id, key, value) {
        if (!ENV_VAR_NAME_PATTERN.test(key)) {
            throw new Error(`Invalid environment variable name: ${key}`);
        }

        try {
            const container = this.docker.getContainer(id);
            const inspectData = await container.inspect();

            if (!inspectData?.State?.Running) {
                throw new Error('Container must be running to update a shell profile.');
            }

            const output = await this.execShellInContainer(id, this.buildShellProfileScript(key, value));
            return output;
        } catch (error) {
            throw new Error(`Failed to update shell profile for container ${id}: ${error.message}`);
        }
    }

    buildCreateOptionsFromInspect(inspectData, env) {
        const config = inspectData.Config || {};
        const hostConfig = inspectData.HostConfig || {};
        const topLevelKeys = [
            'Hostname',
            'Domainname',
            'User',
            'AttachStdin',
            'AttachStdout',
            'AttachStderr',
            'ExposedPorts',
            'Tty',
            'OpenStdin',
            'StdinOnce',
            'Cmd',
            'Healthcheck',
            'ArgsEscaped',
            'Image',
            'Volumes',
            'WorkingDir',
            'Entrypoint',
            'NetworkDisabled',
            'MacAddress',
            'OnBuild',
            'Labels',
            'StopSignal',
            'StopTimeout',
            'Shell'
        ];
        const hostConfigKeys = [
            'AutoRemove',
            'Binds',
            'BlkioWeight',
            'BlkioWeightDevice',
            'CapAdd',
            'CapDrop',
            'Cgroup',
            'CgroupParent',
            'CgroupnsMode',
            'ConsoleSize',
            'CpuCount',
            'CpuPercent',
            'CpuPeriod',
            'CpuQuota',
            'CpuRealtimePeriod',
            'CpuRealtimeRuntime',
            'CpuShares',
            'CpusetCpus',
            'CpusetMems',
            'DeviceCgroupRules',
            'DeviceRequests',
            'Devices',
            'Dns',
            'DnsOptions',
            'DnsSearch',
            'ExtraHosts',
            'GroupAdd',
            'IOMaximumBandwidth',
            'IOMaximumIOps',
            'IpcMode',
            'Isolation',
            'Links',
            'LogConfig',
            'MaskedPaths',
            'Memory',
            'MemoryReservation',
            'MemorySwap',
            'MemorySwappiness',
            'Mounts',
            'NanoCpus',
            'NetworkMode',
            'OomKillDisable',
            'OomScoreAdj',
            'PidMode',
            'PidsLimit',
            'PortBindings',
            'Privileged',
            'PublishAllPorts',
            'ReadonlyPaths',
            'ReadonlyRootfs',
            'RestartPolicy',
            'SecurityOpt',
            'ShmSize',
            'StorageOpt',
            'Sysctls',
            'Tmpfs',
            'Ulimits',
            'UsernsMode',
            'UTSMode',
            'VolumesFrom',
            'Runtime',
            'Init'
        ];

        const createOptions = pickDefined(config, topLevelKeys);
        createOptions.Env = env;
        createOptions.name = (inspectData.Name || '').replace(/^\//, '');
        createOptions.HostConfig = pickDefined(hostConfig, hostConfigKeys);

        if ((!createOptions.HostConfig.Mounts || createOptions.HostConfig.Mounts.length === 0) && Array.isArray(inspectData.Mounts)) {
            createOptions.HostConfig.Mounts = inspectData.Mounts
                .filter(mount => mount.Type && mount.Destination)
                .map((mount) => {
                    const mountConfig = {
                        Type: mount.Type,
                        Target: mount.Destination,
                        ReadOnly: mount.RW === false
                    };

                    if (mount.Type === 'volume') {
                        mountConfig.Source = mount.Name || mount.Source;
                    } else if (mount.Source) {
                        mountConfig.Source = mount.Source;
                    }

                    if (mount.Propagation) {
                        mountConfig.BindOptions = { Propagation: mount.Propagation };
                    }

                    return mountConfig;
                });
        }

        const networks = inspectData.NetworkSettings?.Networks || {};
        const networkNames = Object.keys(networks);
        const primaryNetwork = createOptions.HostConfig.NetworkMode && networks[createOptions.HostConfig.NetworkMode]
            ? createOptions.HostConfig.NetworkMode
            : networkNames[0];

        if (primaryNetwork && !['default', 'bridge', 'host', 'none'].includes(primaryNetwork)) {
            const endpoint = networks[primaryNetwork] || {};
            createOptions.NetworkingConfig = {
                EndpointsConfig: {
                    [primaryNetwork]: pruneUndefined({
                        Aliases: endpoint.Aliases,
                        Links: endpoint.Links,
                        IPAMConfig: endpoint.IPAMConfig
                    })
                }
            };
        }

        return pruneUndefined(createOptions);
    }

    async reconnectSecondaryNetworks(containerId, inspectData) {
        const networks = inspectData.NetworkSettings?.Networks || {};
        const hostNetworkMode = inspectData.HostConfig?.NetworkMode;

        for (const [networkName, endpoint] of Object.entries(networks)) {
            if (networkName === hostNetworkMode) {
                continue;
            }

            if (['bridge', 'host', 'none'].includes(networkName)) {
                continue;
            }

            const network = this.docker.getNetwork(networkName);
            await network.connect({
                Container: containerId,
                EndpointConfig: pruneUndefined({
                    Aliases: endpoint.Aliases,
                    Links: endpoint.Links,
                    IPAMConfig: endpoint.IPAMConfig
                })
            });
        }
    }

    async recreateContainerWithEnvironmentVariable(id, key, value) {
        if (!ENV_VAR_NAME_PATTERN.test(key)) {
            throw new Error(`Invalid environment variable name: ${key}`);
        }

        try {
            const container = this.docker.getContainer(id);
            const inspectData = await container.inspect();
            const mergedEnv = this.mergeEnvironmentVariables(inspectData.Config?.Env || [], key, value);
            const createOptions = this.buildCreateOptionsFromInspect(inspectData, mergedEnv);
            const originalName = createOptions.name;
            const wasRunning = Boolean(inspectData.State?.Running);

            if (wasRunning) {
                await container.stop();
            }

            await container.remove({ force: true });

            const recreatedContainer = await this.docker.createContainer(createOptions);
            await this.reconnectSecondaryNetworks(recreatedContainer.id, inspectData);

            if (wasRunning) {
                await recreatedContainer.start();
            }

            const recreatedInspect = await recreatedContainer.inspect();

            return {
                success: true,
                oldId: id,
                newId: recreatedInspect.Id,
                name: originalName,
                started: wasRunning,
                message: wasRunning
                    ? `Container ${originalName} recreated and started with ${key}.`
                    : `Container ${originalName} recreated with ${key}. Start it to use the updated environment.`
            };
        } catch (error) {
            throw new Error(`Failed to recreate container ${id}: ${error.message}`);
        }
    }

    async execContainer(id, command) {
        try {
            if (this.useWSL) {
                const stdout = await this.executeWSLDockerCommand(`exec ${id} ${command}`);
                let output = stdout.toString('utf8');
                output = output.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '');
                return output;
            }
            const container = this.docker.getContainer(id);
            const exec = await container.exec({
                Cmd: command.split(' '),
                AttachStdout: true,
                AttachStderr: true
            });
            const stream = await exec.start({ hijack: true, stdin: false });
            return new Promise((resolve, reject) => {
                let output = '';
                stream.on('data', (chunk) => { output += chunk.toString(); });
                stream.on('end', () => {
                    output = output.replace(/[\u0001\u0002][\u0000]{3}[\u0000-\uFFFF]{4}/g, '');
                    output = output.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '');
                    resolve(output);
                });
                stream.on('error', reject);
            });
        } catch (error) {
            throw new Error(`Failed to execute command in container ${id}: ${error.message}`);
        }
    }

    async restartContainer(id) {
        try {
            if (this.useWSL) {
                await this.executeWSLDockerCommand(`restart ${id}`);
                return { success: true, message: `Container ${id} restarted (WSL2)` };
            }
            const container = this.docker.getContainer(id);
            await container.restart();
            return { success: true, message: `Container ${id} restarted` };
        } catch (error) {
            throw new Error(`Failed to restart container ${id}: ${error.message}`);
        }
    }

    async getImages() {
        try {
            let images;

            if (this.useWSL) {
                const output = await this.executeWSLDockerCommand("images --format '{{json .}}'");

                // Split by }{ pattern to handle concatenated JSON objects
                let jsonStrings = output.trim();
                if (jsonStrings.includes('}{')) {
                    jsonStrings = jsonStrings.replace(/\}\{/g, '}\n{');
                }

                const lines = jsonStrings.split('\n').filter(line => line.trim());
                images = lines.map(line => {
                    try {
                        const parsed = JSON.parse(line.trim());
                        return {
                            Id: parsed.ID,
                            RepoTags: [parsed.Repository + ':' + parsed.Tag].filter(t => t !== '<none>:<none>'),
                            Created: parsed.CreatedAt,
                            Size: this.parseSizeToBytes(parsed.Size),
                            VirtualSize: this.parseSizeToBytes(parsed.VirtualSize || parsed.Size)
                        };
                    } catch (error) {
                        console.warn('Failed to parse image line:', line, error);
                        return null;
                    }
                }).filter(i => i !== null);
            } else {
                images = await this.docker.listImages();
            }

            // Get containers to check which images are in use
            const containers = await this.getContainers();

            // Add containers array to each image
            images = images.map(image => {
                const imageContainers = containers.filter(container => {
                    // Get clean image ID without sha256: prefix
                    const cleanImageId = image.Id.replace('sha256:', '');
                    const cleanContainerImageId = (container.ImageID || '').replace('sha256:', '');

                    // Check if container's image matches this image by ID or tag
                    return cleanImageId === cleanContainerImageId ||
                        cleanImageId.startsWith(cleanContainerImageId) ||
                        cleanContainerImageId.startsWith(cleanImageId) ||
                        (image.RepoTags && image.RepoTags.some(tag =>
                            container.Image === tag ||
                            container.Image.includes(tag) ||
                            tag.includes(container.Image)
                        ));
                });

                return {
                    ...image,
                    containers: imageContainers.map(c => ({
                        Id: c.Id,
                        Names: c.Names || [c.Name || 'unknown'],
                        State: c.State
                    }))
                };
            });

            return images;
        } catch (error) {
            throw new Error(`Failed to get images: ${error.message}`);
        }
    }

    parseSizeToBytes(sizeStr) {
        if (!sizeStr) return 0;
        const units = { B: 1, KB: 1024, MB: 1024 * 1024, GB: 1024 * 1024 * 1024, TB: 1024 * 1024 * 1024 * 1024 };
        const match = sizeStr.match(/([\d.]+)\s*(\w+)/);
        if (match) {
            const value = parseFloat(match[1]);
            const unit = match[2].toUpperCase();
            return Math.floor(value * (units[unit] || 1));
        }
        return 0;
    }

    async removeImage(id, force = false) {
        try {
            if (this.useWSL) {
                const forceFlag = force ? '-f' : '';
                // Escape the command properly for WSL
                const command = `rmi ${forceFlag} "${id}"`.trim();
                console.log('WSL2 remove image command:', command);
                await this.executeWSLDockerCommand(command);
                return { success: true, message: `Image ${id} removed` };
            }

            const image = this.docker.getImage(id);
            await image.remove({ force });
            return { success: true, message: `Image ${id} removed` };
        } catch (error) {
            throw new Error(`Failed to remove image ${id}: ${error.message}`);
        }
    }

    async pullImage(imageName, io) {
        try {
            if (this.useWSL) {
                const output = await this.executeWSLDockerCommand(`pull "${imageName}"`);
                return { success: true, message: `Image ${imageName} pulled`, output };
            }
            return new Promise((resolve, reject) => {
                this.docker.pull(imageName, (err, stream) => {
                    if (err) {
                        return reject(new Error(`Failed to pull image ${imageName}: ${err.message}`));
                    }
                    this.docker.modem.followProgress(stream, onFinished, onProgress);
                    function onFinished(err, output) {
                        if (err) {
                            return reject(new Error(`Failed to pull image ${imageName}: ${err.message}`));
                        } resolve({ success: true, message: `Image ${imageName} pulled`, output });
                    }
                    function onProgress(event) {
                        // Optionally handle progress events here
                        //send to socket.io using emit
                        io.emit('imagePullProgress', {
                            image: imageName,
                            status: event.status,
                            id: event.id,
                            progress: event.progress || null,
                            detail: event.detail || null

                        });
                    }
                });
            });
        } catch (error) {
            throw new Error(`Failed to pull image ${imageName}: ${error.message}`);
        }
    }

    async getVolumes() {
        try {
            if (this.useWSL) {
                const output = await this.executeWSLDockerCommand("volume ls --format '{{json .}}'");

                // Split by }{ pattern to handle concatenated JSON objects
                let jsonStrings = output.trim();
                if (jsonStrings.includes('}{')) {
                    jsonStrings = jsonStrings.replace(/\}\{/g, '}\n{');
                }

                const lines = jsonStrings.split('\n').filter(line => line.trim());
                const volumes = lines.map(line => {
                    try {
                        const parsed = JSON.parse(line.trim());
                        return {
                            Name: parsed.Name,
                            Driver: parsed.Driver,
                            Mountpoint: parsed.Mountpoint || '',
                            Labels: {},
                            Scope: parsed.Scope || 'local'
                        };
                    } catch (error) {
                        console.warn('Failed to parse volume line:', line, error);
                        return null;
                    }
                }).filter(v => v !== null);
                return volumes;
            }

            const volumes = await this.docker.listVolumes();
            return volumes.Volumes || [];
        } catch (error) {
            throw new Error(`Failed to get volumes: ${error.message}`);
        }
    }

    async removeVolume(name, force = false) {
        try {
            if (this.useWSL) {
                const forceFlag = force ? '-f' : '';
                console.log('WSL2 remove volume command:', `volume rm ${forceFlag} "${name}"`.trim());
                await this.executeWSLDockerCommand(`volume rm ${forceFlag} "${name}"`.trim());
                return { success: true, message: `Volume ${name} removed (WSL2)` };
            }

            const volume = this.docker.getVolume(name);
            await volume.remove({ force });
            return { success: true, message: `Volume ${name} removed` };
        } catch (error) {
            throw new Error(`Failed to remove volume ${name}: ${error.message}`);
        }
    }

    async getNetworks() {
        try {
            if (this.useWSL) {
                const output = await this.executeWSLDockerCommand("network ls --format '{{json .}}'");

                // Split by }{ pattern to handle concatenated JSON objects
                let jsonStrings = output.trim();
                if (jsonStrings.includes('}{')) {
                    jsonStrings = jsonStrings.replace(/\}\{/g, '}\n{');
                }

                const lines = jsonStrings.split('\n').filter(line => line.trim());
                const networks = lines.map(line => {
                    try {
                        const parsed = JSON.parse(line.trim());
                        return {
                            Id: parsed.ID,
                            Name: parsed.Name,
                            Driver: parsed.Driver,
                            Scope: parsed.Scope || 'local',
                            IPAM: { Config: [] },
                            Containers: {},
                            Options: {},
                            Labels: {}
                        };
                    } catch (error) {
                        console.warn('Failed to parse network line:', line, error);
                        return null;
                    }
                }).filter(n => n !== null);
                return networks;
            }

            const networks = await this.docker.listNetworks();
            return networks;
        } catch (error) {
            throw new Error(`Failed to get networks: ${error.message}`);
        }
    }

    async removeNetwork(id, force = false) {
        try {
            if (this.useWSL) {
                const forceFlag = force ? '-f' : '';
                console.log('WSL2 remove network command:', `network rm ${forceFlag} "${id}"`.trim());
                await this.executeWSLDockerCommand(`network rm ${forceFlag} "${id}"`.trim());
                return { success: true, message: `Network ${id} removed (WSL2)` };
            }

            const network = this.docker.getNetwork(id);
            await network.remove({ force });
            return { success: true, message: `Network ${id} removed` };
        } catch (error) {
            throw new Error(`Failed to remove network ${id}: ${error.message}`);
        }
    }

    async getSystemInfo() {
        try {
            const info = await this.docker.info();
            return info;
        } catch (error) {
            throw new Error(`Failed to get system info: ${error.message}`);
        }
    }

    parseHumanBytes(h) {
        if (!h) return 0;
        const units = { b: 1, kb: 1024, kib: 1024, mb: 1024 * 1024, mib: 1024 * 1024, gb: 1024 * 1024 * 1024, gib: 1024 * 1024 * 1024 };
        const m = h.trim().match(/([\d.]+)\s*([a-zA-Z]+)/);
        if (!m) return parseFloat(h) || 0;
        const val = parseFloat(m[1]);
        const unit = m[2].toLowerCase();
        return Math.round(val * (units[unit] || 1));
    }

    /**
     * List all available WSL distros on the system.
     * @returns {Promise<string[]>} Array of distro names
     */
    static async listWslDistros() {
        const { exec } = require('child_process');
        const { promisify } = require('util');
        const execAsync = promisify(exec);

        const hostBridgeBaseUrl = process.env.WSL_HOST_BRIDGE_BASE_URL;
        const hostBridgeUrl = process.env.WSL_HOST_BRIDGE_URL || (hostBridgeBaseUrl ? `${hostBridgeBaseUrl}/wsl/running` : '');

        const getHostBridgeDistros = async () => {
            if (!hostBridgeUrl) {
                return null;
            }

            try {
                const response = await axios.get(hostBridgeUrl, { timeout: 3000 });
                const payload = response.data;

                if (Array.isArray(payload)) {
                    return filterPublicWslDistros(payload);
                }

                if (payload && typeof payload === 'object' && Array.isArray(payload.running)) {
                    return filterPublicWslDistros(payload.running);
                }

                return [];
            } catch (bridgeError) {
                console.warn('WSL host bridge is unavailable:', bridgeError.message);
                return null;
            }
        };

        const bridgeDistros = await getHostBridgeDistros();
        if (bridgeDistros !== null) {
            return bridgeDistros;
        }

        try {
            // In Linux containers, WSL CLI usually does not exist; treat as no distros available.
            try {
                await execAsync(process.platform === 'win32' ? 'where wsl.exe' : 'command -v wsl || command -v wsl.exe');
            } catch (_) {
                return [];
            }

            // wsl.exe -l -q outputs UTF-16LE (UCS-2) encoded text by default
            const { stdout } = await execAsync('wsl.exe -l -q', { encoding: 'buffer' });
            // Decode buffer as utf16le
            const decoded = stdout.toString('utf16le');
            // Split by newlines, trim, and filter out empty lines
            return filterPublicWslDistros(decoded.split(/\r?\n/).map(line => line.trim()).filter(Boolean));
        } catch (error) {
            if (error.message && (error.message.includes('not found') || error.message.includes('is not recognized'))) {
                return [];
            }
            throw new Error('Failed to list WSL distros: ' + error.message);
        }
    }
}

// Export both the class and a default singleton instance
module.exports = new DockerService();
module.exports.DockerService = DockerService;