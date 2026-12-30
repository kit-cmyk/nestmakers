import * as Notifications from 'expo-notifications';
import * as Device from 'expo-device';
import Constants, { AppOwnership } from 'expo-constants';
import { Platform } from 'react-native';
import { supabase } from '@/lib/supabase';

Notifications.setNotificationHandler({
  handleNotification: async () => ({
    shouldShowAlert: true,
    shouldShowBanner: true,
    shouldShowList: true,
    shouldPlaySound: true,
    shouldSetBadge: true,
  }),
});

type NotificationPreference = 'message' | 'like' | 'journey';

export async function registerForPushNotifications(): Promise<string | null> {
  try {
    if (!Device.isDevice) return null;

    // Expo Go can't register push tokens for your own app — requires a dev build.
    if (Constants.appOwnership === AppOwnership.Expo) return null;

    if (Platform.OS === 'android') {
      await Notifications.setNotificationChannelAsync('default', {
        name: 'Kindred',
        importance: Notifications.AndroidImportance.MAX,
        vibrationPattern: [0, 250, 250, 250],
        lightColor: '#C9B1E8',
      });
    }

    const { status: existing } = await Notifications.getPermissionsAsync();
    let finalStatus = existing;

    if (existing !== 'granted') {
      const { status } = await Notifications.requestPermissionsAsync();
      finalStatus = status;
    }

    if (finalStatus !== 'granted') return null;

    const projectId =
      Constants.expoConfig?.extra?.eas?.projectId ??
      Constants.easConfig?.projectId;

    if (!projectId) return null;

    const token = (await Notifications.getExpoPushTokenAsync({ projectId })).data;
    return token;
  } catch {
    // Push notifications not supported in Expo Go (SDK 53+). Requires a dev build.
    return null;
  }
}

export async function savePushToken(userId: string, token: string) {
  await supabase
    .from('profiles')
    .update({ push_token: token })
    .eq('id', userId);
}

// The edge function checks the relationship and writes the text itself.
async function sendUserNotification(recipientId: string, preference: NotificationPreference) {
  try {
    await supabase.functions.invoke('send-user-notification', {
      body: { recipientId, preference },
    });
  } catch {
    // Notifications should never block the user flow.
  }
}

export async function notifyNewMessage(recipientId: string) {
  await sendUserNotification(recipientId, 'message');
}

export async function notifyJourneyConfirmation(partnerId: string) {
  await sendUserNotification(partnerId, 'journey');
}

export async function notifyNewLike(recipientId: string) {
  await sendUserNotification(recipientId, 'like');
}
