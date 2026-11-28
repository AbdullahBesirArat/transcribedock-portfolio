# CV and LinkedIn project text

Counts refer to the tested snapshot in `ENGINEERING_EVIDENCE.md`. Do not describe this as a
deployed or fully published product; the public repository is a source subset.

## English — CV bullets
**TranscribeDock — AI transcription SaaS (TypeScript, PostgreSQL, Supabase)**
- Built an AI worker that generates transcript notes and evidence-cited chat answers, with
  citation validation, verbatim quote snapping and answer-order checks to curb model hallucination.
- Wrote the pure-TypeScript transcript core (word-timed cues, SRT/VTT/text exports pinned by
  golden tests, annotations, speech-coverage map).
- Designed 62 PostgreSQL migrations with row-level security, lease-based job queues and
  provider gating; verified them on a disposable PostgreSQL 15 cluster (229 checks).
- 665 automated unit/integration tests across the published subset (211 core + 454 worker).

## English — LinkedIn project description
TranscribeDock is an AI video/audio transcription product I built end to end. The public
repository is a curated, security-reviewed subset: the AI Notes/Chat worker, the transcript
core library, the PostgreSQL schema and its real-database security tests. Highlights: grounded
AI output with validated citations, Turkish-language evaluation fixtures, RLS-first data design.

## Türkçe — CV maddeleri
**TranscribeDock — Yapay zekâ destekli transkripsiyon SaaS (TypeScript, PostgreSQL, Supabase)**
- Transkript notları ve kanıt atıflı sohbet yanıtları üreten bir AI worker geliştirdim; atıf
  doğrulama, birebir alıntı eşleme ve yanıt sırası kontrolü ile model uydurmasını azalttım.
- Saf TypeScript transkript çekirdeğini yazdım (kelime zamanlı altyazı blokları, golden testli
  SRT/VTT/metin dışa aktarımı, notlar, konuşma kapsama haritası).
- Satır düzeyi güvenlik (RLS), kira tabanlı iş kuyruğu ve sağlayıcı geçidi içeren 62 PostgreSQL
  migrasyonu tasarladım; geçici bir PostgreSQL 15 kümesinde 229 kontrolle doğruladım.
- Yayımlanan alt kümede 665 otomatik test (211 çekirdek + 454 worker).

## Türkçe — LinkedIn proje açıklaması
TranscribeDock, baştan sona geliştirdiğim yapay zekâ destekli video/ses transkripsiyon ürünüdür.
Herkese açık depo, güvenlik incelemesinden geçmiş seçilmiş bir alt kümedir: AI Notlar/Sohbet
worker'ı, transkript çekirdek kütüphanesi, PostgreSQL şeması ve gerçek veritabanı güvenlik
testleri. Öne çıkanlar: doğrulanmış atıflarla temellendirilmiş yapay zekâ çıktısı, Türkçe
değerlendirme verileri, RLS öncelikli veri tasarımı.
