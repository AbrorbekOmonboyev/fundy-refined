import { useQuery } from '@tanstack/react-query';
import { receiptUrls } from '@/features/community/api';

/** Signed links to receipt photos, keyed by storage path; refreshed well before they expire. */
export function useReceiptUrls(receiptPaths: string[]): Record<string, string> {
  const { data } = useQuery({
    queryKey: ['receipt-urls', receiptPaths],
    queryFn: () => receiptUrls(receiptPaths),
    enabled: receiptPaths.length > 0,
    staleTime: 30 * 60 * 1000,
  });
  return data ?? {};
}
