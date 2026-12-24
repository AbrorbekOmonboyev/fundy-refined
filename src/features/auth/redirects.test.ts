import { describe, expect, it } from 'vitest';
import { safeNext } from '@/features/auth/redirects';

const ORIGIN = 'https://fundy.uz';

describe('safeNext', () => {
  it('keeps paths on this site', () => {
    expect(safeNext('/projects/econuz?tab=updates#top', '/', ORIGIN)).toBe('/projects/econuz?tab=updates#top');
    expect(safeNext('/dashboard', '/', ORIGIN)).toBe('/dashboard');
  });

  it('falls back for anything that could leave the site', () => {
    for (const next of [
      null,
      '',
      'https://evil.example',
      '//evil.example',
      '/\\evil.example',
      '/\t/evil.example',
      '/\n/evil.example',
      '/\r//evil.example',
      '/.//evil.example',
      'javascript:alert(1)',
    ]) {
      expect(safeNext(next, '/home', ORIGIN)).toBe('/home');
    }
  });
});
