#include <stdio.h>
#include "pico/stdlib.h"
#include "hardware/uart.h"
#include "hardware/irq.h"
#include "tusb.h"

#define UART_ID uart0
#define BAUD_RATE 115200 // Change to 115000 if strictly non-standard
#define DATA_BITS 8
#define STOP_BITS 1
#define PARITY    UART_PARITY_NONE

#define UART_TX_PIN 0
#define UART_RX_PIN 1

int main() {
    // Initialize TinyUSB CDC
    tusb_init();

    // Initialize UART0
    uart_init(UART_ID, BAUD_RATE);
    gpio_set_function(UART_TX_PIN, GPIO_FUNC_UART);
    gpio_set_function(UART_RX_PIN, GPIO_FUNC_UART);
    
    // Disable hardware flow control (CTS/RTS)
    uart_set_hw_flow(UART_ID, false, false);
    uart_set_format(UART_ID, DATA_BITS, STOP_BITS, PARITY);
    uart_set_fifo_enabled(UART_ID, true);

    uint8_t buf[64];

    while (true) {
        // Service TinyUSB background tasks
        tud_task();

        // 1. Synology UART -> USB Host
        if (uart_is_readable(UART_ID) && tud_cdc_connected()) {
            size_t count = 0;
            while (uart_is_readable(UART_ID) && count < sizeof(buf)) {
                buf[count++] = uart_getc(UART_ID);
            }
            if (count > 0) {
                tud_cdc_write(buf, count);
                tud_cdc_write_flush();
            }
        }

        // 2. USB Host -> Synology UART
        if (tud_cdc_available()) {
            uint32_t count = tud_cdc_read(buf, sizeof(buf));
            if (count > 0 && uart_is_writable(UART_ID)) {
                uart_write_blocking(UART_ID, buf, count);
            }
        }
    }

    return 0;
}
