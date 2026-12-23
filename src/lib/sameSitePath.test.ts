import { describe, expect, it } from 'vitest';
import { sameSitePath } from '@/lib/supabase';

const ORIGIN = 'https://fundy.uz';

describe('sameSitePath', () => {
  it('keeps paths on this site', () => {
    expect(sameSitePath('/explore?q=water', ORIGIN)).toBe('/explore?q=water');
    expect(sameSitePath('/projects/econuz#updates', ORIGIN)).toBe('/projects/econuz#updates');
  });

  it('never returns a link to another site', () => {
    for (const page of [
      '//evil.example',
      '/.//evil.example/login',
      '/\t/evil.example',
      'https://evil.example',
      '/\\evil.example',
    ]) {
      const out = sameSitePath(page, ORIGIN);
      expect(out.startsWith('/')).toBe(true);
      expect(out.startsWith('//')).toBe(false);
      expect(new URL(out, ORIGIN).origin).toBe(ORIGIN);
    }
  });
});
