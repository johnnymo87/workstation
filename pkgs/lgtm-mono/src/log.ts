export function log(message: string): void {
  const line = `[${new Date().toISOString()}] ${message}`;
  process.stderr.write(line + "\n");
}
