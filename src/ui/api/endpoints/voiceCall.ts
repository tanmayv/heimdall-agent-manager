import { cookieJsonFetch, queryErrorStatus } from '../cookieFetch';
import { heimdallApi } from '../heimdallApi';
import type { VoiceProfile } from '../../services/voice/CallManager';

const callApi = heimdallApi.enhanceEndpoints({ addTagTypes: ['VoiceCallProfile'] }).injectEndpoints({
  endpoints: build => ({
    voiceCallProfile: build.query<VoiceProfile | null, void>({
      providesTags: ['VoiceCallProfile'],
      async queryFn() {
        try { return { data: await cookieJsonFetch('/voice/profile') }; }
        catch (error) {
          if (queryErrorStatus(error) === 404) return { data: null };
          return { error: { status: 'CUSTOM_ERROR', error: 'Could not load your voice profile.' } };
        }
      },
    }),
  }),
});
export const useVoiceCallProfile = callApi.useVoiceCallProfileQuery;


// The call click uses the cached profile synchronously to keep mobile audio
// activation inside the gesture. A settings save must refresh that cache.
export function invalidateVoiceCallProfile() {
  return callApi.util.invalidateTags(['VoiceCallProfile']);
}
