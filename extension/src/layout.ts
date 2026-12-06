// Names and paths the client needs: inside the container, the SSH host names Positron connects to, and the labels of
// environment images. The host side's names (containers, volumes, labels) are in server/lib/names.sh.

/** The working user inside the container; created in env/Dockerfile, change both together. */
export const CONTAINER_USER = 'analyst';
export const CONTAINER_HOME = `/home/${CONTAINER_USER}`;

export type Arch = 'x64' | 'arm64';

/**
 * The SSH host name Positron connects to (written to ~/.ssh/fnkcsh/<alias>.conf), shown in Positron's Remote Explorer
 * and window title: the repository's name for the team server (the first host with SSH in the settings), with the
 * host's name in front everywhere else ("local-thesis" on this computer), so local and server windows differ.
 */
export function sshAlias(project: string, host: string, hosts: readonly { name: string; ssh?: string }[]): string {
  return hosts.find((h) => h.ssh)?.name === host ? project : `${host}-${project}`;
}

/** The name of fnkc-ctl 0.3 and before, still recognized for windows opened with it. */
export const legacySshAlias = (project: string, host: string) => `fnkc-${host}--${project}`;

export const projectFolder = (project: string) => `${CONTAINER_HOME}/${project}`;

/** Labels of environment images (env/Dockerfile): the Positron build whose server the image contains. */
export const IMAGE_LABEL = {
  positronVersion: 'positron.version',
  positronCommit: 'positron.commit',
  /** sha256 of the renv.lock the environment was built from. */
  renvLock: 'r-env.lock-sha256',
  rSeries: 'r-env.r-series',
  /** On an image with a Positron server: the R environment image it is built on (env/positron.Dockerfile). */
  base: 'r-env.base',
} as const;
