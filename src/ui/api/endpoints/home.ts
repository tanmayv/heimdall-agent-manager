import { heimdallApi } from '../heimdallApi';
import { cookieJsonFetch, customQueryError } from '../cookieFetch';
import { bridgeIdOf, bridgeIsOnline, bridgeLabel } from '../../utils/bridgeLaunchOptions';
import {
  activityFromWire, recallFromWire, tokenUsageFromWire, uptimeFromWire, RECALL_DAYS,
  type ActivityData, type ActivityMetric, type FleetBridge, type RecallData, type TokenUsageData, type TokenUsageDays, type UptimeData,
} from '../../components/home/widgetData';

/**
 * Home widgets read the Hub's /me/widgets/* family (docs/bridge-telemetry.md).
 * Activity and Uptime come from Hub-owned records; Recall comes from opt-in
 * bridge telemetry in 30-minute windows, and so does Token usage. Fixtures live only in tests.
 */
export const homeApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    getHomeActivity: build.query<ActivityData, ActivityMetric>({
      queryFn: async (metric) => {
        try {
          return { data: activityFromWire(await cookieJsonFetch(`/me/widgets/activity?metric=${encodeURIComponent(metric)}`)) };
        } catch (error) { return { error: customQueryError(error) as any }; }
      },
    }),
    getHomeUptime: build.query<UptimeData, void>({
      queryFn: async () => {
        try {
          return { data: uptimeFromWire(await cookieJsonFetch('/me/widgets/uptime?days=30')) };
        } catch (error) { return { error: customQueryError(error) as any }; }
      },
      providesTags: [{ type: 'Bridges', id: 'LIST' }],
    }),
    getHomeRecall: build.query<RecallData, void>({
      // Labels come from the bridge list; a label failure must not hide the metrics.
      queryFn: async () => {
        try {
          const [recall, bridges] = await Promise.all([
            cookieJsonFetch(`/me/widgets/recall?days=${RECALL_DAYS}`),
            cookieJsonFetch('/bridges').catch(() => []),
          ]);
          const rows = Array.isArray(bridges) ? bridges : bridges?.bridges || [];
          const labels = Object.fromEntries(rows.map((b: any) => [bridgeIdOf(b), bridgeLabel(b)]));
          return { data: recallFromWire(recall, labels) };
        } catch (error) { return { error: customQueryError(error) as any }; }
      },
      // The bridge telemetry switch (Settings → Telemetry) invalidates the bridge list, refreshing this widget.
      providesTags: [{ type: 'Bridges', id: 'LIST' }],
    }),
    getHomeTokenUsage: build.query<TokenUsageData, TokenUsageDays>({
      // One read covers every bridge; the widget filters to the selected one client-side.
      queryFn: async (days) => {
        try {
          const [usage, bridges] = await Promise.all([
            cookieJsonFetch(`/me/widgets/token-usage?days=${days}`),
            cookieJsonFetch('/bridges').catch(() => []),
          ]);
          const rows = Array.isArray(bridges) ? bridges : bridges?.bridges || [];
          const labels = Object.fromEntries(rows.map((b: any) => [bridgeIdOf(b), bridgeLabel(b)]));
          return { data: tokenUsageFromWire(usage, days, labels) };
        } catch (error) { return { error: customQueryError(error) as any }; }
      },
      providesTags: [{ type: 'Bridges', id: 'LIST' }],
    }),
    getHomeFleet: build.query<FleetBridge[], void>({
      // Settings, catalog and identity failures remain local to each bridge row.
      queryFn: async () => {
        try {
          const data = await cookieJsonFetch('/bridges');
          const rows = Array.isArray(data) ? data : data?.bridges || [];
          return { data: rows.map((b: any) => ({
            id: bridgeIdOf(b), label: bridgeLabel(b), online: bridgeIsOnline(b),
            os: String(b.machine_os || b.os || 'Bridge'), agents: 0,
            provider: '', model: '', overrides: [],
          })) };
        } catch (error) { return { error: customQueryError(error) as any }; }
      },
      providesTags: [{ type: 'Bridges', id: 'LIST' }],
    }),
  }),
});
export const {
  useGetHomeActivityQuery, useGetHomeUptimeQuery, useGetHomeRecallQuery, useGetHomeTokenUsageQuery, useGetHomeFleetQuery,
} = homeApi;
