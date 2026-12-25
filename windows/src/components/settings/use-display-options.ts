import { fireMotionShock } from "@/components/motion-field"
import { saveReduceAnimations, saveShowTotalSpend, saveShowTrayInsight } from "@/lib/settings"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

export function useDisplayOptions() {
  const showTrayInsight = useAppPreferencesStore((state) => state.showTrayInsight);
  const setShowTrayInsight = useAppPreferencesStore((state) => state.setShowTrayInsight);
  const showTotalSpend = useAppPreferencesStore((state) => state.showTotalSpend);
  const setShowTotalSpend = useAppPreferencesStore((state) => state.setShowTotalSpend);

  const onTrayInsightChange = async (checked: boolean) => {
    const prev = showTrayInsight;
    setShowTrayInsight(checked);
    try {
      await saveShowTrayInsight(checked);
    } catch (e) {
      console.error(e);
      setShowTrayInsight(prev);
    }
  };

  const onTotalSpendChange = async (checked: boolean) => {
    const prev = showTotalSpend;
    setShowTotalSpend(checked);
    try {
      await saveShowTotalSpend(checked);
    } catch (e) {
      console.error(e);
      setShowTotalSpend(prev);
    }
  };

  return { showTrayInsight, onTrayInsightChange, showTotalSpend, onTotalSpendChange };
}

export function useReduceAnimations() {
  const reduceAnimations = useAppPreferencesStore((s) => s.reduceAnimations);
  const setReduceAnimations = useAppPreferencesStore((s) => s.setReduceAnimations);

  const onChange = async (checked: boolean) => {
    const prev = reduceAnimations;
    setReduceAnimations(checked);
    if (!checked) fireMotionShock();
    try {
      await saveReduceAnimations(checked);
    } catch (e) {
      console.error(e);
      setReduceAnimations(prev);
    }
  };

  return { reduceAnimations, onChange };
}
