import {
  ACTIVITY_OPTIONS, NO_ACTIVITY, NO_AVOID, PAIR_CHOICES, UNKNOWN_INTEREST,
} from "./model";

// A release supplies the subject names and compared categories, not the wording
// or ordering of these steps. The server verifies both inputs on every replay.
export const QUESTIONNAIRE_VERSION = "discover-1";
export const INTEREST_TITLE = "Что тебе интересно изучать?";
export const ACTIVITY_TITLE = "Какой формат учебной работы тебе ближе?";
export const AVOID_PREFIX = "Какие области хотелось бы изучать ";
export const AVOID_EMPHASIS = "меньше";
export const COMPARE_TITLE = "Что из двух хочется изучать чаще?";
export const UNKNOWN_LABEL = "Пока трудно выбрать";
export const SKIP_LABEL = "Не уверен — пропустить";
export const ALL_LABEL = "Готов попробовать всё";

export const QUESTIONNAIRE = {
  version: QUESTIONNAIRE_VERSION,
  questions: [
    { code: "interests", title: INTEREST_TITLE, kind: "multi_choice", taxonomy: true,
      options: [{ code: UNKNOWN_INTEREST, label: UNKNOWN_LABEL }] },
    { code: "activity", title: ACTIVITY_TITLE, kind: "single_choice", taxonomy: false,
      options: [
        ...ACTIVITY_OPTIONS.map(({ key, title }) => ({ code: key, label: title })),
        { code: NO_ACTIVITY, label: SKIP_LABEL },
      ] },
    { code: "avoid", title: AVOID_PREFIX + AVOID_EMPHASIS + "?", kind: "multi_choice", taxonomy: true,
      options: [{ code: NO_AVOID, label: ALL_LABEL }] },
    { code: "compare", title: COMPARE_TITLE, kind: "scale", taxonomy: true,
      options: PAIR_CHOICES.map(({ value, title }) => ({ code: String(value), label: title })) },
  ],
} as const;
