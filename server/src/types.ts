import type { Project } from './projects.ts';

export type Request = {
  id: string;
  projectId: string;
  text: string;
  mode: 'ask' | 'draft';
  imageBase64?: string;
};

export type Snapshot = {
  id: string;
  projectId: string;
  status: 'queued' | 'running' | 'review' | 'completed' | 'cancelled' | 'failed';
  progress: string;
  answer?: string;
  error?: string;
  approval?: { id: string; content: string; destination: string; expiresAt: string };
};

export interface Agent {
  run(project: Project, request: Request, progress: (status: string) => void, signal: AbortSignal): Promise<string>;
  close(): void;
}

export class SafeError extends Error {}
