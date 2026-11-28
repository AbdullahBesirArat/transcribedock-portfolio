import { describe, expect, it } from "vitest";
import { checkFidelity } from "./notes-fidelity.js";

describe("Notes claim fidelity", () => {
  it.each([
    ["tr", "Ek ödenek talep etmeyeceğiz.", "Ek ödenek talep edeceğiz.", "negation"],
    ["en", "The team won't request funding.", "We will request funding.", "negation"],
    ["en", "No additional funding.", "Additional funding.", "negation"],
    ["en", "The trial starts next week.", "The trial starts this week.", "number_or_date"],
    [
      "tr",
      "Onarım 12 Mayıs'a kadar tamamlanacak.",
      "Onarım 12 Haziran'a kadar tamamlanacak.",
      "number_or_date",
    ],
    [
      "en",
      "The review is on Friday, 5 June.",
      "The review is on Friday, 6 June.",
      "number_or_date",
    ],
    ["tr", "Üç hata bulundu.", "Dört hata bulundu.", "number_or_date"],
    ["en", "The total was 1.5 hours.", "The total was 1.7 hours.", "number_or_date"],
    ["tr", "Hataları düzeltmemiz gerekiyor.", "Hatalar düzeltilecek.", "modality"],
    ["tr", "Rapor yarın tamamlanabilir.", "Rapor yarın tamamlanacak.", "modality"],
    ["tr", "Rapor yarın tamamlanacak.", "Rapor yarın tamamlanmalı.", "modality"],
    ["en", "The team may file the report.", "The team will file the report.", "modality"],
    ["en", "The team will file the report.", "The team must file the report.", "modality"],
  ] as const)("rejects %s claim drift in %s", (language, quote, text, issue) => {
    expect(checkFidelity(text, [quote], language).rejected).toContain(issue);
  });

  it.each([
    ["tr", "Ek ödenek talep etmeyeceğiz.", "Ek ödenek talebi yapılmayacak."],
    ["tr", "Üç sorun kaydedildi.", "3 sorun tespit edildi."],
    ["tr", "Dosyayı yarın göndermemiz gerekiyor.", "Dosya yarın gönderilmeli."],
    ["tr", "Kurul raporu onaylayabilir.", "Raporun onaylanması mümkün."],
    ["en", "We must fix three defects by June 5.", "Fixing 3 defects by 5th June is required."],
    ["en", "The team will not remove the feature.", "The team will retain the feature."],
    ["en", "The patch may ship in May.", "The patch could ship in May."],
    ["en", "Yayın 5 Haziran'da başlayacak.", "The launch is on June 5."],
    [
      "en",
      "We must test the update and will ship it on Friday.",
      "The update will ship on Friday.",
    ],
  ] as const)("accepts %s paraphrases of %s", (language, quote, text) => {
    expect(checkFidelity(text, [quote], language).rejected).toEqual([]);
  });

  it("leaves selective summaries and mixed evidence for review", () => {
    expect(
      checkFidelity(
        "The team will file the report.",
        ["The team may file the report.", "We have 4 open issues."],
        "en",
      ),
    ).toEqual({ rejected: [], hints: ["omitted_number_or_date", "modality"] });
  });
});
