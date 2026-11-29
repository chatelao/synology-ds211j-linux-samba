#include <Arduino.h>

// Change to 115000 only if your Synology console strictly requires 115,000 bps.
static constexpr uint32_t BAUD_RATE = 115200;
static constexpr uint8_t UART0_TX_PIN = 0; // GP0 -> Synology RX (3.3V TTL)
static constexpr uint8_t UART0_RX_PIN = 1; // GP1 <- Synology TX (3.3V TTL)
static constexpr size_t BUF_SIZE = 256;

static uint8_t usb_to_uart_buf[BUF_SIZE];
static uint8_t uart_to_usb_buf[BUF_SIZE];

void setup() {
  Serial.begin(BAUD_RATE);

  Serial1.setTX(UART0_TX_PIN);
  Serial1.setRX(UART0_RX_PIN);
  Serial1.setFIFOSize(128);
  Serial1.begin(BAUD_RATE);
}

void loop() {
  // 1. Synology UART (Serial1) -> USB CDC (Serial)
  int uart_avail = Serial1.available();
  if (uart_avail > 0) {
    size_t to_read = static_cast<size_t>(uart_avail);
    if (to_read > BUF_SIZE) {
      to_read = BUF_SIZE;
    }
    size_t n = Serial1.readBytes(reinterpret_cast<char*>(uart_to_usb_buf), to_read);
    if (n > 0) {
      Serial.write(uart_to_usb_buf, n);
    }
  }

  // 2. USB CDC (Serial) -> Synology UART (Serial1)
  int usb_avail = Serial.available();
  if (usb_avail > 0) {
    size_t to_read = static_cast<size_t>(usb_avail);
    if (to_read > BUF_SIZE) {
      to_read = BUF_SIZE;
    }
    size_t n = Serial.readBytes(reinterpret_cast<char*>(usb_to_uart_buf), to_read);
    if (n > 0) {
      Serial1.write(usb_to_uart_buf, n);
    }
  }
}
